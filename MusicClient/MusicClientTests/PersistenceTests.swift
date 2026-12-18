import Foundation
import os
import Testing
@testable import MusicClient

@MainActor
private func eventually(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<200 where !condition() {
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

private final class Counter: Sendable {
    private let value = OSAllocatedUnfairLock(initialState: 0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

struct JSONFileTests {
    @Test func distinguishesMissingLoadedAndCorrupt() throws {
        let directory = TestEnvironment.temporaryDirectory()
        let url = directory.appendingPathComponent("file.json")
        guard case .missing = JSONFile.load([Int].self, from: url) else { Issue.record("expected missing"); return }

        try JSONEncoder().encode([1, 2]).write(to: url)
        guard case .loaded(let value) = JSONFile.load([Int].self, from: url) else { Issue.record("expected loaded"); return }
        #expect(value == [1, 2])

        try Data("{not json".utf8).write(to: url)
        guard case .corrupt = JSONFile.load([Int].self, from: url) else { Issue.record("expected corrupt"); return }
    }

    @Test func quarantinesAndReportsOnlyWithASignal() throws {
        let directory = TestEnvironment.temporaryDirectory()
        let url = directory.appendingPathComponent("file.json")
        try Data("garbage".utf8).write(to: url)

        // Read-only readers leave the file alone.
        #expect(JSONFile.load([Int].self, from: url, corruptFiles: nil) == nil)
        #expect(FileManager.default.fileExists(atPath: url.path))

        let signal = CorruptFileSignal()
        let reports = Counter()
        signal.setHandler { reports.increment() }
        #expect(JSONFile.load([Int].self, from: url, corruptFiles: signal) == nil)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: url.appendingPathExtension("corrupt").path))
        #expect(reports.count == 1)

        // A missing file isn't a report.
        #expect(JSONFile.load([Int].self, from: url, corruptFiles: signal) == nil)
        #expect(reports.count == 1)
    }

    @Test func signalDeliversReportsMadeBeforeTheHandler() {
        let signal = CorruptFileSignal()
        signal.report()
        signal.report()
        let reports = Counter()
        signal.setHandler { reports.increment() }
        #expect(reports.count == 1, "pending reports collapse into one")
        signal.report()
        #expect(reports.count == 2)
    }
}

@MainActor
struct CorruptLibraryRecoveryTests {
    @Test func damagedAlbumIndexIsQuarantinedAndRebuiltBySync() async throws {
        let root = TestEnvironment.temporaryDirectory()
        try Data("[{\"truncated\":".utf8).write(to: root.appendingPathComponent("albums.json"))

        let settings = TestEnvironment.settings()
        settings.lastSyncDate = Date(timeIntervalSince1970: 1_000)
        let source = FakeSource()
        source.albums = [TestData.album("a1"), TestData.album("a2")]
        let service = MusicService(sources: [.jellyfin: source], settings: settings)
        let session = try await service.authenticate(sourceType: .jellyfin, serverAddress: "http://recover.test", username: "u", password: "p")
        service.activate(Account(id: UUID(), sourceType: .jellyfin, serverURL: session.serverURL, serverID: nil,
                                 userID: session.userID, username: "u", lastUsedAt: Date()), session: session)

        let corruptFiles = CorruptFileSignal()
        let store = MediaStore(rootDirectory: root, corruptFiles: corruptFiles)
        let libraryIndex = LibraryIndex(storageDirectory: root, corruptFiles: corruptFiles)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("albums.json.corrupt").path))

        let library = LibraryStore(
            musicService: service,
            mediaStore: store,
            downloader: Downloader(musicService: service, mediaStore: store, configuration: TestEnvironment.ephemeralStubConfiguration()),
            artworkLoader: ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession()),
            libraryIndex: libraryIndex,
            settings: settings,
            corruptFiles: corruptFiles
        )

        #expect(await eventually { library.albums.count == 2 })
        #expect(await eventually { settings.lastSyncDate.map { $0.timeIntervalSince1970 > 1_000 } ?? false })
        let rebuilt = try JSONDecoder().decode([Album].self, from: Data(contentsOf: root.appendingPathComponent("albums.json")))
        #expect(Set(rebuilt.map(\.id)) == ["a1", "a2"])
    }

    @Test func damagedSongIndexWhileSignedOutForgetsTheLastSync() async {
        let root = TestEnvironment.temporaryDirectory()
        try? Data("nope".utf8).write(to: root.appendingPathComponent("songs.json"))
        let settings = TestEnvironment.settings()
        settings.lastSyncDate = Date()
        let service = MusicService(sources: [.jellyfin: FakeSource()], settings: settings)
        let corruptFiles = CorruptFileSignal()
        let store = MediaStore(rootDirectory: root, corruptFiles: corruptFiles)
        let library = LibraryStore(
            musicService: service,
            mediaStore: store,
            downloader: Downloader(musicService: service, mediaStore: store, configuration: TestEnvironment.ephemeralStubConfiguration()),
            artworkLoader: ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession()),
            libraryIndex: LibraryIndex(storageDirectory: root, corruptFiles: corruptFiles),
            settings: settings,
            corruptFiles: corruptFiles
        )
        // The next sign-in sees no last sync and runs a full one.
        #expect(await eventually { settings.lastSyncDate == nil })
        #expect(library.lastSyncDate == nil)
        #expect(!library.isSyncing)
    }

    @Test func damagedAlbumMetadataIsTreatedAsMissing() throws {
        let root = TestEnvironment.temporaryDirectory()
        let signal = CorruptFileSignal()
        let store = MediaStore(rootDirectory: root, corruptFiles: signal)
        try Data("}".utf8).write(to: store.metadataURL(albumID: "a1"))
        #expect(store.loadAlbumMetadata(albumID: "a1") == nil)
        #expect(!store.albumIDsWithMetadata().contains("a1"))
    }
}
