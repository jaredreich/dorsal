import Foundation
import Testing
@testable import MusicClient

@MainActor
private struct AccountRig {
    let root = TestEnvironment.temporaryDirectory()
    let credentials = InMemoryCredentialStore()
    let source = FakeSource()
    let defaults = UserDefaults(suiteName: "AccountTests-\(UUID().uuidString)")!

    func makeEnvironment() -> AppEnvironment {
        AppEnvironment(
            settings: AppSettings(defaults: defaults, groupDefaults: nil),
            sources: [.jellyfin: source],
            credentials: credentials,
            storageRoot: root,
            downloadConfiguration: TestEnvironment.ephemeralStubConfiguration()
        )
    }
}

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 where !condition() {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

@MainActor
struct AccountMatchingTests {
    private let account = Account(id: UUID(), sourceType: .jellyfin, serverURL: "http://h:8096/", serverID: "S1",
                                  userID: "U1", username: "Alice", lastUsedAt: Date())

    @Test func matchesBySeverIDAndUserIDWhenAvailable() {
        #expect(account.matches(sourceType: .jellyfin, serverURL: "https://new-address", serverID: "S1", userID: "U1", username: "x"))
        #expect(!account.matches(sourceType: .jellyfin, serverURL: "http://h:8096", serverID: "S2", userID: "U1", username: "Alice"))
        #expect(!account.matches(sourceType: .jellyfin, serverURL: "http://h:8096", serverID: "S1", userID: "U2", username: "Alice"))
    }

    @Test func fallsBackToURLAndUsername() {
        #expect(account.matches(sourceType: .jellyfin, serverURL: "HTTP://H:8096", serverID: nil, userID: nil, username: "alice"))
        #expect(!account.matches(sourceType: .jellyfin, serverURL: "http://other", serverID: nil, userID: nil, username: "alice"))
    }
}

@MainActor
struct AccountSessionTests {
    @Test func firstSignInActivatesAndSyncs() async throws {
        let rig = AccountRig()
        rig.source.albums = [TestData.album("a1")]
        let env = rig.makeEnvironment()
        #expect(!env.musicService.isAuthenticated)

        try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "alice",
                                     password: "pw", activation: .activate)
        let account = try #require(env.musicService.activeAccount)
        #expect(env.settings.activeAccountID == account.id)
        #expect(env.mediaStore.rootDirectory == SharedStorage.accountRoot(account.id, storageRoot: rig.root))
        #expect(rig.credentials.sessions[account.id] != nil)
        #expect(await eventually { env.library.albums.map(\.id) == ["a1"] })
        #expect(await eventually { env.settings.lastSyncDate != nil })
    }

    @Test func addingAnAccountKeepsTheActiveOne() async throws {
        let rig = AccountRig()
        let env = rig.makeEnvironment()
        let first = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "alice",
                                                 password: "pw", activation: .activate)
        let second = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "bob",
                                                  password: "pw", activation: .activateIfNoneActive)
        #expect(first.id != second.id)
        #expect(env.musicService.activeAccount?.id == first.id)
        #expect(env.accounts.accounts.count == 2)
        #expect(env.accounts.isSignedIn(second.id))
    }

    @Test func deferredSignInStoresTheAccountWithoutActivating() async throws {
        let rig = AccountRig()
        let env = rig.makeEnvironment()
        let account = try await env.session.signIn(
            sourceType: .jellyfin, serverAddress: "http://music.test", username: "alice",
            password: "pw", activation: .doNotActivate
        )
        #expect(env.musicService.activeAccount == nil)
        #expect(env.settings.activeAccountID == nil)
        #expect(env.accounts.isSignedIn(account.id))
        #expect(rig.credentials.sessions[account.id] != nil)
    }

    @Test func signingInAgainReusesTheAccount() async throws {
        let rig = AccountRig()
        let env = rig.makeEnvironment()
        let first = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "alice",
                                                 password: "pw", activation: .activate)
        await env.session.signOut(first.id)
        // Same server ID and user ID, new address.
        let again = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "https://music.example.com", username: "alice",
                                                 password: "pw", activation: .activate)
        #expect(again.id == first.id)
        #expect(env.accounts.accounts.count == 1)
        #expect(env.accounts.account(id: first.id)?.serverURL == "https://music.example.com")
    }

    @Test func switchingIsolatesLibraryStateAndPlayback() async throws {
        let rig = AccountRig()
        let env = rig.makeEnvironment()
        let alice = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "alice",
                                                 password: "pw", activation: .activate)
        let bob = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "bob",
                                               password: "pw", activation: .activateIfNoneActive)
        env.library.addToRecentlyPlayed(albumID: "alice-album")
        env.settings.savedPlayback = SavedPlaybackState(albumID: "al", songID: "s1", currentTime: 12, wasPlaying: false)
        env.player.send(.restore([TestData.song("s1")], index: 0, position: 12))
        #expect(env.player.currentSong != nil)

        await env.session.switchTo(bob.id)
        #expect(env.musicService.activeAccount?.id == bob.id)
        #expect(env.player.currentSong == nil)
        #expect(env.library.recentlyPlayedAlbumIDs.isEmpty)
        #expect(env.settings.savedPlayback == nil)
        #expect(env.mediaStore.rootDirectory.lastPathComponent == bob.id.uuidString)

        await env.session.switchTo(alice.id)
        #expect(env.library.recentlyPlayedAlbumIDs == ["alice-album"])
        #expect(env.settings.savedPlayback?.songID == "s1")
    }

    @Test func signOutKeepsTheAccountAndItsContent() async throws {
        let rig = AccountRig()
        let env = rig.makeEnvironment()
        let alice = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "alice",
                                                 password: "pw", activation: .activate)
        let file = env.mediaStore.destinationURL(songID: "s1", fileExtension: "m4a")
        try Data("x".utf8).write(to: file)

        await env.session.signOut(alice.id)
        #expect(!env.musicService.isAuthenticated)
        #expect(env.settings.activeAccountID == nil)
        #expect(env.accounts.accounts.map(\.id) == [alice.id])
        #expect(!env.accounts.isSignedIn(alice.id))
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(!env.mediaStore.isCached(songID: "s1"))
    }

    @Test func removeDeletesCredentialsStateAndFiles() async throws {
        let rig = AccountRig()
        let env = rig.makeEnvironment()
        let alice = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "alice",
                                                 password: "pw", activation: .activate)
        env.library.addToRecentlyPlayed(albumID: "x")
        let folder = SharedStorage.accountRoot(alice.id, storageRoot: rig.root)
        #expect(FileManager.default.fileExists(atPath: folder.path))

        await env.session.remove(alice.id)
        #expect(env.accounts.accounts.isEmpty)
        #expect(rig.credentials.sessions.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(rig.defaults.object(forKey: AppSettings.scopedKey("recentlyPlayedAlbumIds", alice.id)) == nil)
    }

    @Test func clearOfflineContentOfAnInactiveAccount() async throws {
        let rig = AccountRig()
        let env = rig.makeEnvironment()
        let alice = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "alice",
                                                 password: "pw", activation: .activate)
        let song = env.mediaStore.destinationURL(songID: "s1", fileExtension: "m4a")
        try Data("x".utf8).write(to: song)
        try Data("meta".utf8).write(to: env.mediaStore.metadataURL(albumID: "a1"))
        _ = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "bob",
                                         password: "pw", activation: .activate)

        env.session.clearOfflineContent(alice.id)
        #expect(!FileManager.default.fileExists(atPath: song.path))
        let aliceRoot = SharedStorage.accountRoot(alice.id, storageRoot: rig.root)
        #expect(FileManager.default.fileExists(atPath: aliceRoot.appendingPathComponent("albums/a1.json").path))
        #expect(env.accounts.isSignedIn(alice.id))
    }

    @Test func adoptsTheExistingSignInAndLibrary() async throws {
        let rig = AccountRig()
        rig.credentials.legacy = SourceSession(serverURL: "http://music.test", serverID: nil, username: "alice",
                                              userID: "U1", credential: "old-token")
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: rig.root.appendingPathComponent("songs"), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: rig.root.appendingPathComponent("albums"), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: rig.root.appendingPathComponent("songs/s1.m4a"))
        let metadata = AlbumMetadata(album: TestData.album("a1"), songs: [TestData.song("s1", album: "a1")])
        try JSONEncoder().encode(metadata).write(to: rig.root.appendingPathComponent("albums/a1.json"))
        try JSONEncoder().encode([TestData.album("a1")]).write(to: rig.root.appendingPathComponent("albums.json"))
        rig.defaults.set(try JSONEncoder().encode(["a1"]), forKey: "recentlyPlayedAlbumIds")

        let env = rig.makeEnvironment()
        let account = try #require(env.musicService.activeAccount)
        #expect(account.username == "alice")
        #expect(rig.credentials.legacy == nil)
        #expect(rig.credentials.sessions[account.id]?.credential == "old-token")
        #expect(env.mediaStore.isCached(songID: "s1"))
        #expect(env.library.albums.map(\.id) == ["a1"])
        #expect(env.library.recentlyPlayedAlbumIDs == ["a1"])
        #expect(!fileManager.fileExists(atPath: rig.root.appendingPathComponent("songs/s1.m4a").path))
    }

    @Test func aSyncNeverWritesIntoAnotherAccount() async throws {
        let rig = AccountRig()
        let env = rig.makeEnvironment()
        let alice = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "alice",
                                                 password: "pw", activation: .activate)
        let bob = try await env.session.signIn(sourceType: .jellyfin, serverAddress: "http://music.test", username: "bob",
                                               password: "pw", activation: .activateIfNoneActive)
        rig.source.albumsByUsername = ["alice": [TestData.album("alice-only")], "bob": [TestData.album("bob-only")]]
        rig.source.fetchDelay = .milliseconds(200)

        let sync = Task { try await env.library.sync() }
        try await Task.sleep(for: .milliseconds(50))
        // Bob has never synced, so switching starts his own first sync.
        await env.session.switchTo(bob.id)
        await #expect(throws: CancellationError.self) { try await sync.value }

        #expect(await eventually { env.library.albums.map(\.id) == ["bob-only"] })
        #expect(!env.library.albums.contains { $0.id == "alice-only" })
        #expect(await eventually { !env.library.isSyncing })
        await env.session.switchTo(alice.id)
        #expect(env.library.albums.isEmpty)
    }
}
