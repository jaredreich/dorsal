import Foundation
import Testing
@testable import MusicClient

struct JellyfinDecodingTests {
    private func decodeItems(_ json: String) throws -> JellyfinItemsResponse {
        try JSONDecoder().decode(JellyfinItemsResponse.self, from: Data(json.utf8))
    }

    @Test func decodesItemsLenientlyAndKeepsRawCount() throws {
        let page = try decodeItems("""
        {"TotalRecordCount": 3, "Items": [
          {"Id": "a1", "Name": "Album", "AlbumArtist": "Artist", "ProductionYear": "not a number",
           "ChildCount": 9, "ImageTags": {"Primary": "tag1"}, "DateCreated": "2024-05-01T10:20:30.123Z"},
          42,
          {"Id": "a2", "Name": "No Artist"}
        ]}
        """)
        #expect(page.totalRecordCount == 3)
        #expect(page.items.count == 3)
        #expect(page.items[1] == nil)
        let first = try #require(page.items[0])
        #expect(first.productionYear == nil)
        #expect(first.childCount == 9)
    }

    @Test func mapsAlbum() throws {
        let item = JellyfinItem(id: "a1", name: "Album", albumArtist: "Artist", productionYear: 2001,
                                childCount: 9, imageTags: ["Primary": "tag1"], dateCreated: "2024-05-01T10:20:30.123Z")
        let album = try #require(JellyfinMapper.album(from: item))
        #expect(album.id == "a1")
        #expect(album.name == "Album")
        #expect(album.artistName == "Artist")
        #expect(album.year == 2001)
        #expect(album.songCount == 9)
        #expect(album.artworkRevision == "tag1")
        let expected = ISO8601DateFormatter().date(from: "2024-05-01T10:20:30Z")!.addingTimeInterval(0.123)
        let dateAdded = try #require(album.dateAdded)
        #expect(abs(dateAdded.timeIntervalSince(expected)) < 0.0005)
    }

    @Test func albumRequiresAlbumArtist() {
        #expect(JellyfinMapper.album(from: JellyfinItem(id: "a", name: "n")) == nil)
        #expect(JellyfinMapper.album(from: JellyfinItem(name: "n", albumArtist: "x")) == nil)
    }

    @Test func mapsLibrarySongPreferringAlbumArtist() throws {
        let item = JellyfinItem(id: "s1", name: "Song", album: "Album", albumID: "a1", albumArtist: "Album Artist",
                                artists: ["Track Artist"], runTimeTicks: 1_234_000_000, indexNumber: 3,
                                parentIndexNumber: 2, mediaSources: [JellyfinMediaSource(eTag: "etag1")])
        let song = try #require(JellyfinMapper.librarySong(from: item))
        #expect(song.artistName == "Album Artist")
        #expect(song.albumID == "a1")
        #expect(song.albumName == "Album")
        #expect(song.duration == 123.4)
        #expect(song.trackNumber == 3)
        #expect(song.discNumber == 2)
        #expect(song.mediaTag == "etag1")
    }

    @Test func librarySongFallsBackToTrackArtistThenUnknown() throws {
        let withArtists = JellyfinItem(id: "s", name: "n", album: "al", albumID: "a", artists: ["T"])
        #expect(JellyfinMapper.librarySong(from: withArtists)?.artistName == "T")
        let bare = JellyfinItem(id: "s", name: "n", album: "al", albumID: "a")
        #expect(JellyfinMapper.librarySong(from: bare)?.artistName == "", "unknown artists are stored empty and shown localized")
        let noAlbumID = JellyfinItem(id: "s", name: "n", album: "al")
        #expect(JellyfinMapper.librarySong(from: noAlbumID) == nil)
    }

    @Test func mapsAlbumSongUsingTrackArtistAndGivenAlbumID() throws {
        let item = JellyfinItem(id: "s1", name: "Song", album: "Album", albumID: "ignored",
                                albumArtist: "Album Artist", artists: ["Track Artist"], runTimeTicks: 600_000_000)
        let song = try #require(JellyfinMapper.albumSong(from: item, albumID: "a1"))
        #expect(song.artistName == "Track Artist")
        #expect(song.albumID == "a1")
        #expect(song.duration == 60)
        let noArtists = JellyfinItem(id: "s", name: "n", album: "al", albumArtist: "AA")
        #expect(JellyfinMapper.albumSong(from: noArtists, albumID: "a")?.artistName == "", "unknown artists are stored empty and shown localized")
    }

    @Test func decodesAuthenticationResponse() throws {
        let json = #"{"AccessToken": "tok", "User": {"Id": "u1", "Name": "me"}, "ServerId": "x"}"#
        let response = try JSONDecoder().decode(JellyfinAuthenticationResponse.self, from: Data(json.utf8))
        #expect(response.accessToken == "tok")
        #expect(response.user.id == "u1")
    }
}

struct JellyfinAPITests {
    private func api(host: String, session: URLSession) -> JellyfinAPI {
        JellyfinAPI(serverURL: "http://\(host):8096", userID: "u1", token: "tok",
                    deviceID: "dev", clientVersion: "1.3", urlSession: session)
    }

    private func page(_ ids: Range<Int>, total: Int?) -> Data {
        let items = ids.map { #"{"Id": "a\#($0)", "Name": "Album \#($0)", "AlbumArtist": "X"}"# }.joined(separator: ",")
        let totalField = total.map { #""TotalRecordCount": \#($0), "# } ?? ""
        return Data(#"{\#(totalField)"Items": [\#(items)]}"#.utf8)
    }

    @Test func pagesUntilShortPageAndReportsProgress() async throws {
        let host = "paging.test"
        let pageSize = JellyfinAPI.pageSize
        let total = pageSize + 3
        StubURLProtocol.register(host: host) { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
            let start = Int(query.first { $0.name == "StartIndex" }!.value!)!
            let count = min(pageSize, total - start)
            return .init(body: self.page(start..<(start + count), total: total))
        }
        let recorder = ProgressRecorder()
        let items = try await api(host: host, session: StubURLProtocol.makeSession())
            .pagedItems(query: "IncludeItemTypes=MusicAlbum&Recursive=true", progress: { recorder.values.append($0) })

        #expect(items.count == total)
        let requests = StubURLProtocol.recordedRequests(host: host)
        #expect(requests.count == 2)
        #expect(requests[0].url?.absoluteString == "http://paging.test:8096/Users/u1/Items?IncludeItemTypes=MusicAlbum&Recursive=true&StartIndex=0&Limit=\(pageSize)")
        #expect(requests[1].url?.absoluteString.hasSuffix("&StartIndex=\(pageSize)&Limit=\(pageSize)") == true)
        let progress = await recorder.values
        #expect(progress.count == 2)
        #expect(progress.last == 1.0)
    }

    @Test func sendsAuthorizationHeaders() async throws {
        let host = "headers.test"
        StubURLProtocol.register(host: host) { _ in .init(body: self.page(0..<1, total: 1)) }
        _ = try await api(host: host, session: StubURLProtocol.makeSession()).pagedItems(query: "q=1", progress: nil)
        let request = try #require(StubURLProtocol.recordedRequests(host: host).first)
        let expected = #"MediaBrowser Client="MusicClient", Device="iOS", DeviceId="dev", Version="1.3", Token="tok""#
        #expect(request.value(forHTTPHeaderField: "Authorization") == expected)
        #expect(request.value(forHTTPHeaderField: "X-Emby-Authorization") == expected)
    }

    @Test func authenticationOmitsTokenAndPostsCredentials() async throws {
        let host = "auth.test"
        StubURLProtocol.register(host: host) { _ in
            .init(body: Data(#"{"AccessToken": "newtok", "User": {"Id": "u9"}}"#.utf8))
        }
        let api = JellyfinAPI(serverURL: "http://\(host):8096", userID: nil, token: nil,
                              deviceID: "dev", clientVersion: "1.3", urlSession: StubURLProtocol.makeSession())
        let response = try await api.authenticate(username: "me", password: "pw")
        #expect(response.accessToken == "newtok")
        let request = try #require(StubURLProtocol.recordedRequests(host: host).first)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.path == "/Users/AuthenticateByName")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("Token=") == false)
        let body = try #require(request.bodyData)
        let json = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
        #expect(json == ["Username": "me", "Pw": "pw"])
    }

    @Test func mapsHTTPFailures() async throws {
        let host = "status.test"
        StubURLProtocol.register(host: host) { request in
            .init(statusCode: request.url!.path.contains("AuthenticateByName") ? 401 : 503, body: Data())
        }
        let api = api(host: host, session: StubURLProtocol.makeSession())
        await #expect(throws: SourceError.invalidCredentials) {
            _ = try await api.authenticate(username: "me", password: "bad")
        }
        await #expect(throws: SourceError.serverError(statusCode: 503)) {
            _ = try await api.item(id: "x")
        }
    }

    @Test func unreachableServerMapsToServerUnreachable() async throws {
        // No handler registered for this host: the stub fails with cannotFindHost.
        let api = api(host: "nowhere.test", session: StubURLProtocol.makeSession())
        await #expect(throws: SourceError.serverUnreachable) {
            _ = try await api.item(id: "x")
        }
    }

    @Test func artworkRequestURL() {
        let api = JellyfinAPI(serverURL: "http://h:8096", userID: "u", token: "t", deviceID: "d", clientVersion: "v")
        let request = api.artworkRequest(itemID: "a1")
        #expect(request?.url?.absoluteString == "http://h:8096/Items/a1/Images/Primary?maxHeight=500&quality=90&format=Jpg")
        #expect(request?.cachePolicy == .reloadIgnoringLocalCacheData)
        #expect(request?.value(forHTTPHeaderField: "Authorization")?.contains("Token=\"t\"") == true)
    }

    @Test func audioRequestURLs() {
        let api = JellyfinAPI(serverURL: "http://h:8096", userID: "u", token: "t", deviceID: "d", clientVersion: "v")
        #expect(api.audioRequest(songID: "s1", bitrate: nil)?.url?.absoluteString == "http://h:8096/Audio/s1/stream?static=true")
        #expect(api.audioRequest(songID: "s1", bitrate: 128000)?.url?.absoluteString ==
                "http://h:8096/Audio/s1/universal?audioCodec=aac&container=m4a&transcodingContainer=m4a&maxStreamingBitrate=128000&transcodingProtocol=http")
    }
}

@MainActor
final class ProgressRecorder {
    var values: [Double] = []
}
