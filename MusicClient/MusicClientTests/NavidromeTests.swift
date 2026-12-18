import Foundation
import Testing
@testable import MusicClient

private func json(_ string: String) -> StubURLProtocol.Response {
    StubURLProtocol.Response(body: Data(string.utf8))
}

private func ok(_ payload: String = "") -> String {
    let body = payload.isEmpty ? "" : ", \(payload)"
    return #"{"subsonic-response": {"status": "ok", "version": "1.16.1"\#(body)}}"#
}

private func failed(code: Int) -> String {
    #"{"subsonic-response": {"status": "failed", "version": "1.16.1", "error": {"code": \#(code), "message": "nope"}}}"#
}

private func query(_ request: URLRequest) -> [String: String] {
    let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
    return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
}

struct NavidromeDecodingTests {
    @Test func decodesAlbumListLeniently() throws {
        let data = Data(ok(#""albumList2": {"album": [{"id": "a1", "name": "A", "year": "x", "coverArt": "al-a1_5"}, 7, {"id": "a2"}]}"#).utf8)
        let envelope = try JSONDecoder().decode(SubsonicEnvelope<SubsonicAlbumList>.self, from: data)
        #expect(envelope.response.isOK)
        let albums = try #require(envelope.response.payload).albums
        #expect(albums.count == 3)
        #expect(albums[0]?.year == nil)
        #expect(albums[0]?.coverArt == "al-a1_5")
        #expect(albums[1] == nil)
    }

    @Test func decodesAlbumDetailWithSongs() throws {
        let data = Data(ok(#""album": {"id": "a1", "name": "A", "artist": "Ar", "song": [{"id": "s1", "title": "T", "albumId": "a1", "track": 2}]}"#).utf8)
        let detail = try #require(try JSONDecoder().decode(SubsonicEnvelope<SubsonicAlbumDetail>.self, from: data).response.payload)
        #expect(detail.album.name == "A")
        #expect(detail.songs.count == 1)
        #expect(detail.songs[0]?.track == 2)
    }

    @Test func decodesFailureEnvelope() throws {
        let envelope = try JSONDecoder().decode(SubsonicEnvelope<SubsonicEmpty>.self, from: Data(failed(code: 40).utf8))
        #expect(!envelope.response.isOK)
        #expect(envelope.response.error?.code == 40)
    }

    @Test func mapsAlbum() throws {
        let dto = SubsonicAlbum(id: "a1", name: "Album", artist: "Artist", year: 1999, songCount: 10,
                                created: "2024-05-01T10:20:30.123Z", coverArt: "al-a1_abc")
        let album = try #require(NavidromeMapper.album(from: dto))
        #expect(album.artistName == "Artist")
        #expect(album.year == 1999)
        #expect(album.songCount == 10)
        #expect(album.artworkRevision == "al-a1_abc")
        #expect(album.dateAdded != nil)
        #expect(NavidromeMapper.album(from: SubsonicAlbum(id: "a", name: "n", year: 0))?.year == nil)
        #expect(NavidromeMapper.album(from: SubsonicAlbum(id: "a"))?.artistName == nil)
        #expect(NavidromeMapper.album(from: SubsonicAlbum(id: "a", name: "n"))?.artistName == "", "unknown artists are stored empty and shown localized")
    }

    @Test func mapsSongWithFallbacksAndRevision() throws {
        let dto = SubsonicSong(id: "s1", title: "Song", artist: "Ar", track: 3, discNumber: 1, duration: 200,
                               size: 1234, suffix: "flac", bitRate: 900)
        let song = try #require(NavidromeMapper.song(from: dto, albumID: "a1", albumName: "Album"))
        #expect(song.albumID == "a1")
        #expect(song.albumName == "Album")
        #expect(song.duration == 200)
        #expect(song.mediaTag == "1234|flac|200|900|||")
        #expect(NavidromeMapper.song(from: dto) == nil, "no album ID")
        #expect(NavidromeMapper.mediaRevision(SubsonicSong(id: "s")) == nil)
        let changed = SubsonicSong(id: "s1", title: "Song", duration: 200, size: 1235, suffix: "flac", bitRate: 900)
        #expect(NavidromeMapper.mediaRevision(changed) != song.mediaTag)
    }

    @Test func parsesDatesWithAndWithoutFraction() {
        #expect(NavidromeMapper.parseDate("2024-05-01T10:20:30Z") != nil)
        #expect(NavidromeMapper.parseDate("2024-05-01T10:20:30.5Z") != nil)
        #expect(NavidromeMapper.parseDate("yesterday") == nil)
    }
}

struct NavidromeAPITests {
    @Test func tokenMatchesSubsonicReferenceVector() {
        // From the Subsonic API documentation.
        #expect(NavidromeAPI.token(password: "sesame", salt: "c19b2d") == "26719a1196d2a940705a59634eb18eab")
    }

    @Test func saltsAreRandomHex() {
        let a = NavidromeAPI.makeSalt(), b = NavidromeAPI.makeSalt()
        #expect(a.count == 12)
        #expect(a.allSatisfy { $0.isHexDigit })
        #expect(a != b)
    }

    @Test func buildsAuthenticatedURLs() throws {
        let api = NavidromeAPI(serverURL: "http://nd.local:4533", credentials: .token(username: "u", token: "t", salt: "s"))
        let request = try #require(api.streamRequest(songID: "s1"))
        #expect(request.url?.path == "/rest/stream")
        let q = query(request)
        #expect(q == ["id": "s1", "format": "raw", "u": "u", "t": "t", "s": "s", "v": "1.16.1", "c": "MusicClient", "f": "json"])

        let keyed = NavidromeAPI(serverURL: "http://nd.local", credentials: .apiKey("k"))
        let art = try #require(keyed.coverArtRequest(coverArtID: "al-1", size: 500))
        #expect(art.url?.path == "/rest/getCoverArt")
        #expect(query(art)["apiKey"] == "k")
        #expect(query(art)["u"] == nil)
        #expect(query(art)["id"] == "al-1")
        #expect(query(art)["size"] == "500")
        #expect(art.url?.redactedForLogging == "http://nd.local/rest/getCoverArt?<redacted>")
    }

    @Test func mapsErrorCodes() {
        for code in [40, 41, 42, 43, 44, 50] {
            #expect(NavidromeAPI.error(for: SubsonicErrorDTO(code: code, message: nil)) == .invalidCredentials)
        }
        #expect(NavidromeAPI.error(for: SubsonicErrorDTO(code: 70, message: nil)) == .serverError(statusCode: 70))
        #expect(NavidromeAPI.error(for: nil) == .unexpectedResponse)
    }

    @Test func progressFraction() {
        #expect(NavidromeAPI.fraction(done: 500, total: 1000, lastPageCount: 500) == 0.5)
        #expect(NavidromeAPI.fraction(done: 500, total: nil, lastPageCount: 500) == 0.5)
        #expect(NavidromeAPI.fraction(done: 1000, total: nil, lastPageCount: 500) > 0.5)
        #expect(NavidromeAPI.fraction(done: 12, total: nil, lastPageCount: 12) == 1)
    }
}

@MainActor
struct NavidromeSourceTests {
    private let session = StubURLProtocol.makeSession()

    @Test func passwordSignInUsesSaltedToken() async throws {
        let host = "nd-password.test"
        StubURLProtocol.register(host: host) { request in
            let q = query(request)
            guard q["u"] == "alice", let salt = q["s"], q["t"] == NavidromeAPI.token(password: "pw", salt: salt) else {
                return json(failed(code: 40))
            }
            return json(ok())
        }
        let source = NavidromeSource(urlSession: session)
        let signedIn = try await source.authenticate(serverURL: "http://\(host)", username: " alice ", password: "pw")
        #expect(signedIn.username == "alice")
        #expect(signedIn.credentialExtra != nil)
        #expect(signedIn.credential != "pw", "the password itself is never stored")
        #expect(source.canRestore(signedIn))
        #expect(NavidromeSource.credentials(signedIn) == .token(username: "alice", token: signedIn.credential, salt: signedIn.credentialExtra!))
        #expect(StubURLProtocol.recordedRequests(host: host).map { $0.url?.path } == ["/rest/ping"])
    }

    @Test func wrongPasswordIsInvalidCredentials() async {
        let host = "nd-wrong.test"
        StubURLProtocol.register(host: host) { _ in json(failed(code: 40)) }
        let source = NavidromeSource(urlSession: session)
        await #expect(throws: SourceError.invalidCredentials) {
            _ = try await source.authenticate(serverURL: "http://\(host)", username: "alice", password: "bad")
        }
    }

    @Test func httpErrorsAndGarbageMapToSourceErrors() async {
        let source = NavidromeSource(urlSession: session)
        StubURLProtocol.register(host: "nd-500.test") { _ in StubURLProtocol.Response(statusCode: 500, body: Data()) }
        await #expect(throws: SourceError.serverError(statusCode: 500)) {
            _ = try await source.authenticate(serverURL: "http://nd-500.test", username: "a", password: "b")
        }
        StubURLProtocol.register(host: "nd-html.test") { _ in StubURLProtocol.Response(body: Data("<html>".utf8)) }
        await #expect(throws: SourceError.unexpectedResponse) {
            _ = try await source.authenticate(serverURL: "http://nd-html.test", username: "a", password: "b")
        }
        await #expect(throws: SourceError.serverUnreachable) {
            _ = try await source.authenticate(serverURL: "http://nd-unregistered.test", username: "a", password: "b")
        }
    }

    @Test func apiKeySignInResolvesUsername() async throws {
        let host = "nd-apikey.test"
        StubURLProtocol.register(host: host) { request in
            let q = query(request)
            guard q["apiKey"] == "key123", q["u"] == nil else { return json(failed(code: 44)) }
            switch request.url?.path {
            case "/rest/tokenInfo": return json(ok(#""tokenInfo": {"username": "bob"}"#))
            default: return json(ok())
            }
        }
        let source = NavidromeSource(urlSession: session)
        let signedIn = try await source.authenticate(serverURL: "http://\(host)", username: "", password: "key123")
        #expect(signedIn.username == "bob")
        #expect(signedIn.credential == "key123")
        #expect(signedIn.credentialExtra == nil)
        #expect(NavidromeSource.credentials(signedIn) == .apiKey("key123"))
    }

    @Test func pagesThroughAlbumsAndSongs() async throws {
        let host = "nd-paging.test"
        let total = NavidromeAPI.pageSize + 3
        StubURLProtocol.register(host: host) { request in
            let q = query(request)
            switch request.url?.path {
            case "/rest/getAlbumList2":
                #expect(q["type"] == "alphabeticalByName")
                let offset = Int(q["offset"] ?? "") ?? -1
                let count = max(0, min(NavidromeAPI.pageSize, total - offset))
                let albums = (0..<count).map { #"{"id": "a\#(offset + $0)", "name": "A\#(offset + $0)", "coverArt": "al-\#(offset + $0)"}"# }
                return json(ok(#""albumList2": {"album": [\#(albums.joined(separator: ","))]}"#))
            case "/rest/search3":
                #expect(q["query"] == "")
                #expect(q["albumCount"] == "0")
                let offset = Int(q["songOffset"] ?? "") ?? -1
                let count = max(0, min(NavidromeAPI.pageSize, total - offset))
                let songs = (0..<count).map { #"{"id": "s\#(offset + $0)", "title": "T", "albumId": "a1"}"# }
                return json(ok(#""searchResult3": {"song": [\#(songs.joined(separator: ","))]}"#))
            default:
                return json(failed(code: 0))
            }
        }
        let source = NavidromeSource(urlSession: session)
        let signedIn = SourceSession(serverURL: "http://\(host)", username: "u", userID: nil, credential: "t", credentialExtra: "s")
        let albums = try await source.fetchAllAlbums(session: signedIn, progress: nil)
        #expect(albums.count == total)
        #expect(albums.last?.artworkRevision == "al-\(total - 1)")
        let recorder = ProgressRecorder()
        let songs = try await source.fetchAllSongs(session: signedIn) { recorder.values.append($0) }
        #expect(songs.count == total)
        #expect(recorder.values.last == 1)
        #expect(recorder.values == recorder.values.sorted())
        #expect(StubURLProtocol.recordedRequests(host: host).count == 4)
    }

    @Test func albumSongsUseAlbumFallbacks() async throws {
        let host = "nd-album.test"
        StubURLProtocol.register(host: host) { request in
            #expect(query(request)["id"] == "a1")
            return json(ok(#""album": {"id": "a1", "name": "Album", "artist": "Ar", "song": [{"id": "s1", "title": "T"}, {"title": "no id"}]}"#))
        }
        let source = NavidromeSource(urlSession: session)
        let signedIn = SourceSession(serverURL: "http://\(host)", username: "u", userID: nil, credential: "k")
        let songs = try await source.fetchSongs(albumID: "a1", session: signedIn)
        #expect(songs.map(\.id) == ["s1"])
        #expect(songs.first?.albumID == "a1")
        #expect(songs.first?.albumName == "Album")
        let album = try await source.fetchAlbum(id: "a1", session: signedIn)
        #expect(album?.name == "Album")
    }

    @Test func noIncrementalSyncAndArtworkNeedsRevision() async {
        let source = NavidromeSource(urlSession: session)
        let signedIn = SourceSession(serverURL: "http://nd.test", username: "u", userID: nil, credential: "k")
        #expect(!source.capabilities.supportsIncrementalSync)
        #expect(source.capabilities.supportsAPIKeySignIn)
        await #expect(throws: SourceError.unsupported) {
            _ = try await source.fetchAlbumsChanged(since: .now, session: signedIn, progress: nil)
        }
        await #expect(throws: SourceError.unsupported) {
            _ = try await source.fetchSongAlbumIDsChanged(since: .now, session: signedIn)
        }
        #expect(source.artworkRequest(albumID: "a1", revision: nil, session: signedIn) == nil)
        let request = source.artworkRequest(albumID: "a1", revision: "al-a1_x", session: signedIn)
        #expect(request.map(query)?["id"] == "al-a1_x")
        let song = Song(id: "s1", name: "n", artistName: "a", albumName: "al", albumID: "a1", duration: nil,
                        trackNumber: nil, discNumber: nil, mediaTag: nil)
        let audio = source.audioRequest(for: song, quality: .original, session: signedIn)
        #expect(audio.map(query)?["format"] == "raw")
    }

    @Test func cannotRestoreWithoutUsernameForTokenAuth() {
        let source = NavidromeSource(urlSession: session)
        #expect(!source.canRestore(SourceSession(serverURL: "http://x", username: nil, userID: nil, credential: "t", credentialExtra: "s")))
        #expect(!source.canRestore(SourceSession(serverURL: "http://x", username: "u", userID: nil, credential: "")))
        #expect(source.canRestore(SourceSession(serverURL: "http://x", username: "u", userID: nil, credential: "k")))
    }
}
