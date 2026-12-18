import Foundation
import Testing
@testable import MusicClient

struct ServerAddressTests {
    @Test(arguments: [
        ("192.168.1.5:8096", "http://192.168.1.5:8096"),
        ("localhost:8096", "http://localhost:8096"),
        ("  https://music.example.com/  ", "https://music.example.com"),
        ("http://host:8096/jellyfin//", "http://host:8096/jellyfin"),
        ("HTTPS://Music.Example.com", "HTTPS://Music.Example.com"),
    ])
    func normalizes(input: String, expected: String) {
        #expect(ServerAddress.normalize(input) == expected)
    }

    @Test(arguments: ["", "   ", "http://", "ftp://example.com", "http://host/?x=1", "://nohost"])
    func rejects(input: String) {
        #expect(ServerAddress.normalize(input) == nil)
    }
}

struct SourceHTTPTests {
    @Test func statusMapping() {
        #expect(SourceHTTP.error(forStatusCode: 200) == nil)
        #expect(SourceHTTP.error(forStatusCode: 204) == nil)
        #expect(SourceHTTP.error(forStatusCode: 401) == .invalidCredentials)
        #expect(SourceHTTP.error(forStatusCode: 403) == .invalidCredentials)
        #expect(SourceHTTP.error(forStatusCode: 404) == .serverError(statusCode: 404))
        #expect(SourceHTTP.error(forStatusCode: 500) == .serverError(statusCode: 500))
    }
}

@MainActor
struct SetupErrorMessageTests {
    @Test func mapsErrorsToMessages() {
        #expect(ServerSetupView.message(for: SourceError.invalidCredentials) == "setup.error.invalid_credentials")
        #expect(ServerSetupView.message(for: SourceError.invalidURL) == "setup.error.invalid_url")
        #expect(ServerSetupView.message(for: SourceError.serverUnreachable) == "setup.error.server_unreachable")
        #expect(ServerSetupView.message(for: SourceError.serverError(statusCode: 500)) == "setup.error.server_error")
        #expect(ServerSetupView.message(for: URLError(.badURL)) == "setup.error.server_error")
    }
}

@MainActor
struct MusicServiceTests {
    private func makeService(_ source: FakeSource = FakeSource(), settings: AppSettings? = nil) -> MusicService {
        MusicService(sources: [.jellyfin: source],
                     settings: settings ?? AppSettings(defaults: UserDefaults(suiteName: "MusicServiceTests-\(UUID().uuidString)")!, groupDefaults: nil))
    }

    private func account(_ session: SourceSession) -> Account {
        Account(id: UUID(), sourceType: .jellyfin, serverURL: session.serverURL, serverID: session.serverID,
                userID: session.userID, username: session.username ?? "", lastUsedAt: Date())
    }

    @Test func authenticateNormalizesTheAddress() async throws {
        let source = FakeSource()
        let service = makeService(source)
        let session = try await service.authenticate(sourceType: .jellyfin, serverAddress: " 10.0.0.2:8096/ ", username: "me", password: "pw")
        #expect(source.lastAuthenticatedURL == "http://10.0.0.2:8096")
        #expect(session.serverURL == "http://10.0.0.2:8096")
        #expect(!service.isAuthenticated) // authenticating doesn't activate
    }

    @Test func invalidAddressFailsWithoutContactingSource() async {
        let source = FakeSource()
        let service = makeService(source)
        await #expect(throws: SourceError.invalidURL) {
            _ = try await service.authenticate(sourceType: .jellyfin, serverAddress: "ftp://nope", username: "me", password: "pw")
        }
        #expect(source.lastAuthenticatedURL == nil)
    }

    @Test func activateAndDeactivateBroadcast() async throws {
        let service = makeService()
        var changes = service.authenticationChanges.stream().makeAsyncIterator()
        let session = try await service.authenticate(sourceType: .jellyfin, serverAddress: "http://h", username: "me", password: "p")
        service.activate(account(session), session: session)
        #expect(service.isAuthenticated)
        #expect(service.username == "me")
        #expect(await changes.next() == true)
        service.deactivate()
        #expect(!service.isAuthenticated)
        #expect(service.activeAccount == nil)
        #expect(await changes.next() == false)
    }

    @Test func requestsFailWhenNoAccountIsActive() async {
        let service = makeService()
        await #expect(throws: SourceError.notSignedIn) {
            _ = try await service.fetchAllAlbums()
        }
        #expect(service.audioRequest(for: TestData.song("s")) == nil)
        #expect(service.artworkRequest(albumID: "a", revision: nil) == nil)
    }

    @Test func audioRequestUsesSelectedQuality() async throws {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "MusicServiceTests-\(UUID().uuidString)")!, groupDefaults: nil)
        settings.audioQuality = .kbps192
        let source = FakeSource()
        let service = makeService(source, settings: settings)
        let session = try await service.authenticate(sourceType: .jellyfin, serverAddress: "http://h", username: "u", password: "p")
        service.activate(account(session), session: session)
        _ = service.audioRequest(for: TestData.song("s"))
        #expect(source.lastAudioQuality == .kbps192)
    }
}

@MainActor
struct ChangeBroadcasterTests {
    @Test func deliversToEverySubscriber() async {
        let broadcaster = ChangeBroadcaster<Int>()
        var first = broadcaster.stream().makeAsyncIterator()
        var second = broadcaster.stream().makeAsyncIterator()
        broadcaster.send(7)
        #expect(await first.next() == 7)
        #expect(await second.next() == 7)
        #expect(broadcaster.subscriberCount == 2)
    }
}
