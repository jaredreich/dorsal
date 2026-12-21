import CryptoKit
import Foundation

/// Navidrome's Subsonic API client. Authentication lives in query items, so
/// request URLs contain credentials and must only be logged redacted.
struct NavidromeAPI: Sendable {
    enum Credentials: Sendable, Equatable {
        case token(username: String, token: String, salt: String)
        case apiKey(String)
    }

    let serverURL: String
    let credentials: Credentials?
    var urlSession: URLSession = .shared

    static let apiVersion = "1.16.1"
    static let clientName = "MusicClient"
    static let pageSize = 500

    static func token(password: String, salt: String) -> String {
        Insecure.MD5.hash(data: Data((password + salt).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func makeSalt() -> String {
        (0..<12).map { _ in String(format: "%x", Int.random(in: 0..<16)) }.joined()
    }


    func url(_ endpoint: String, _ parameters: [URLQueryItem] = [], credentials override: Credentials? = nil) throws -> URL {
        guard var components = URLComponents(string: "\(serverURL)/rest/\(endpoint)") else {
            throw SourceError.invalidURL
        }
        var items = parameters
        switch override ?? credentials {
        case .token(let username, let token, let salt):
            items += [URLQueryItem(name: "u", value: username), URLQueryItem(name: "t", value: token), URLQueryItem(name: "s", value: salt)]
        case .apiKey(let key):
            items.append(URLQueryItem(name: "apiKey", value: key))
        case nil:
            break
        }
        items += [
            URLQueryItem(name: "v", value: Self.apiVersion),
            URLQueryItem(name: "c", value: Self.clientName),
            URLQueryItem(name: "f", value: "json"),
        ]
        components.queryItems = items
        guard let url = components.url else { throw SourceError.invalidURL }
        return url
    }

    func streamRequest(songID: String) -> URLRequest? {
        // Request original files; default server transcoding is Opus, unsupported by the engine.
        guard let url = try? url("stream", [URLQueryItem(name: "id", value: songID), URLQueryItem(name: "format", value: "raw")]) else {
            return nil
        }
        return URLRequest(url: url)
    }

    func coverArtRequest(coverArtID: String, size: Int) -> URLRequest? {
        guard let url = try? url("getCoverArt", [URLQueryItem(name: "id", value: coverArtID), URLQueryItem(name: "size", value: String(size))]) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }


    func ping(credentials: Credentials) async throws {
        _ = try await call("ping", [], credentials: credentials, as: SubsonicEmpty.self, requirePayload: false)
    }

    func username(forAPIKey key: String) async throws -> String {
        let info = try await call("tokenInfo", [], credentials: .apiKey(key), as: SubsonicTokenInfo.self)
        guard let username = info?.username, !username.isEmpty else { throw SourceError.unexpectedResponse }
        return username
    }

    func allAlbums(progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [SubsonicAlbum?] {
        var albums: [SubsonicAlbum?] = []
        var offset = 0
        while true {
            try Task.checkCancellation()
            let (page, total) = try await callWithTotal(
                "getAlbumList2",
                [URLQueryItem(name: "type", value: "alphabeticalByName"),
                 URLQueryItem(name: "size", value: String(Self.pageSize)),
                 URLQueryItem(name: "offset", value: String(offset))],
                as: SubsonicAlbumList.self
            )
            let items = page?.albums ?? []
            albums += items
            offset += items.count
            if let progress {
                await progress(Self.fraction(done: offset, total: total, lastPageCount: items.count))
            }
            if items.count < Self.pageSize { break }
        }
        return albums
    }

    func allSongs(progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [SubsonicSong?] {
        var songs: [SubsonicSong?] = []
        var offset = 0
        while true {
            try Task.checkCancellation()
            let page = try await call(
                "search3",
                [URLQueryItem(name: "query", value: ""),
                 URLQueryItem(name: "artistCount", value: "0"),
                 URLQueryItem(name: "albumCount", value: "0"),
                 URLQueryItem(name: "songCount", value: String(Self.pageSize)),
                 URLQueryItem(name: "songOffset", value: String(offset))],
                as: SubsonicSearchResult.self
            )
            let items = page?.songs ?? []
            songs += items
            offset += items.count
            if let progress {
                await progress(Self.fraction(done: offset, total: nil, lastPageCount: items.count))
            }
            if items.count < Self.pageSize { break }
        }
        return songs
    }

    func album(id: String) async throws -> SubsonicAlbumDetail? {
        try await call("getAlbum", [URLQueryItem(name: "id", value: id)], as: SubsonicAlbumDetail.self)
    }

    static func fraction(done: Int, total: Int?, lastPageCount: Int) -> Double {
        if lastPageCount < pageSize { return 1 }
        if let total, total > 0 { return min(1, Double(done) / Double(total)) }
        return Double(done) / Double(done + pageSize)
    }


    private func call<P: Decodable & Sendable>(_ endpoint: String, _ parameters: [URLQueryItem], credentials override: Credentials? = nil,
                                               as type: P.Type, requirePayload: Bool = true) async throws -> P? {
        try await callWithTotal(endpoint, parameters, credentials: override, as: type, requirePayload: requirePayload).payload
    }

    private func callWithTotal<P: Decodable & Sendable>(_ endpoint: String, _ parameters: [URLQueryItem], credentials override: Credentials? = nil,
                                                        as type: P.Type, requirePayload: Bool = true) async throws -> (payload: P?, total: Int?) {
        let request = URLRequest(url: try url(endpoint, parameters, credentials: override))
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw SourceError.serverUnreachable
        }
        guard let httpResponse = response as? HTTPURLResponse else { throw SourceError.unexpectedResponse }
        // Subsonic reports most errors in HTTP 200 bodies; some proxies use HTTP status.
        let envelope = try? JSONDecoder().decode(SubsonicEnvelope<P>.self, from: data)
        if let envelope, !envelope.response.isOK {
            throw Self.error(for: envelope.response.error)
        }
        if let error = SourceHTTP.error(forStatusCode: httpResponse.statusCode) {
            throw error
        }
        guard let envelope else { throw SourceError.unexpectedResponse }
        if requirePayload, envelope.response.payload == nil { throw SourceError.unexpectedResponse }
        let total = httpResponse.value(forHTTPHeaderField: "X-Total-Count").flatMap(Int.init)
        return (envelope.response.payload, total)
    }

    /// Subsonic errors: 40 credentials, 41 token auth unsupported, 42–44 API key, 50 unauthorized.
    static func error(for dto: SubsonicErrorDTO?) -> SourceError {
        switch dto?.code {
        case 40, 41, 42, 43, 44, 50: return .invalidCredentials
        case let code?: return .serverError(statusCode: code)
        case nil: return .unexpectedResponse
        }
    }
}
