import Foundation

/// Jellyfin HTTP API: request construction, authorization headers, paging and
/// decoding. Value type with no main-actor state, so network and JSON work
/// runs off the main thread.
struct JellyfinAPI: Sendable {
    let serverURL: String
    let userID: String?
    let token: String?
    let deviceID: String
    let clientVersion: String
    var urlSession: URLSession = .shared

    static let pageSize = 500

    // MARK: - Requests

    func authorizationHeader(includeToken: Bool) -> String {
        var header = "MediaBrowser Client=\"MusicClient\", Device=\"iOS\", DeviceId=\"\(deviceID)\", Version=\"\(clientVersion)\""
        if includeToken, let token {
            header += ", Token=\"\(token)\""
        }
        return header
    }

    func request(_ urlString: String, method: String = "GET", includeToken: Bool = true) throws -> URLRequest {
        guard let url = URL(string: urlString) else {
            throw SourceError.invalidURL
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let header = authorizationHeader(includeToken: includeToken)
        request.setValue(header, forHTTPHeaderField: "Authorization")
        // TODO: Remove X-Emby-Authorization once min supported Jellyfin version is 10.8+
        request.setValue(header, forHTTPHeaderField: "X-Emby-Authorization")
        return request
    }

    /// The album's primary image, resized by the server.
    func artworkRequest(itemID: String) -> URLRequest? {
        guard var request = try? request("\(serverURL)/Items/\(itemID)/Images/Primary?maxHeight=500&quality=90&format=Jpg") else {
            return nil
        }
        // The URL stays the same when the image changes; always revalidate.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    func audioRequest(songID: String, bitrate: Int?) -> URLRequest? {
        let urlString: String
        if let bitrate {
            urlString = "\(serverURL)/Audio/\(songID)/universal?audioCodec=aac&container=m4a&transcodingContainer=m4a&maxStreamingBitrate=\(bitrate)&transcodingProtocol=http"
        } else {
            urlString = "\(serverURL)/Audio/\(songID)/stream?static=true"
        }
        return try? request(urlString)
    }

    // MARK: - Calls

    func authenticate(username: String, password: String) async throws -> JellyfinAuthenticationResponse {
        struct Body: Encodable {
            let Username: String
            let Pw: String
        }
        var request = try request("\(serverURL)/Users/AuthenticateByName", method: "POST", includeToken: false)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(Username: username, Pw: password))

        let data = try await SourceHTTP.data(for: request, session: urlSession)
        return try decode(JellyfinAuthenticationResponse.self, from: data)
    }

    /// Pages through `/Users/{id}/Items` with the given query (without paging
    /// parameters). `progress` receives the fraction of TotalRecordCount fetched.
    func pagedItems(query: String, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [JellyfinItem?] {
        let userID = try requireUserID()
        let pageSize = Self.pageSize
        var startIndex = 0
        var totalCount: Int?
        var allItems: [JellyfinItem?] = []
        var lastPageCount = pageSize

        repeat {
            try Task.checkCancellation()
            let request = try request("\(serverURL)/Users/\(userID)/Items?\(query)&StartIndex=\(startIndex)&Limit=\(pageSize)")
            let data = try await SourceHTTP.data(for: request, session: urlSession)
            let page = try decode(JellyfinItemsResponse.self, from: data)

            if totalCount == nil {
                totalCount = page.totalRecordCount
            }

            allItems.append(contentsOf: page.items)
            lastPageCount = page.items.count
            startIndex += page.items.count

            if let total = totalCount, total > 0, let progress {
                let fraction = Double(min(startIndex, total)) / Double(total)
                await progress(fraction)
            }
        } while lastPageCount == pageSize && (totalCount.map { startIndex < $0 } ?? true)

        return allItems
    }

    func item(id: String) async throws -> JellyfinItem {
        let userID = try requireUserID()
        let request = try request("\(serverURL)/Users/\(userID)/Items/\(id)")
        let data = try await SourceHTTP.data(for: request, session: urlSession)
        return try decode(JellyfinItem.self, from: data)
    }

    func childItems(parentID: String) async throws -> [JellyfinItem?] {
        let userID = try requireUserID()
        let request = try request("\(serverURL)/Users/\(userID)/Items?ParentId=\(parentID)&Fields=MediaSources")
        let data = try await SourceHTTP.data(for: request, session: urlSession)
        return try decode(JellyfinItemsResponse.self, from: data).items
    }

    // MARK: - Helpers

    private func requireUserID() throws -> String {
        guard let userID, token != nil else { throw SourceError.notSignedIn }
        return userID
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw SourceError.unexpectedResponse
        }
    }

    /// Jellyfin's `MinDateLastSaved` filter value.
    static func dateParameter(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }
}
