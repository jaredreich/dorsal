import Foundation
import Testing
import UIKit
@testable import MusicClient

// MARK: - Helpers

enum TestEnvironment {
    static func temporaryDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MusicClientTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor
    static func settings() -> AppSettings {
        AppSettings(defaults: UserDefaults(suiteName: "MediaLayerTests-\(UUID().uuidString)")!, groupDefaults: nil)
    }

    /// A MusicService signed in to `http://<host>` through a FakeSource.
    @MainActor
    static func signedInService(host: String) async throws -> MusicService {
        let service = MusicService(sources: [.jellyfin: FakeSource()], settings: settings())
        let session = try await service.authenticate(sourceType: .jellyfin, serverAddress: "http://\(host)", username: "u", password: "p")
        let account = Account(id: UUID(), sourceType: .jellyfin, serverURL: session.serverURL, serverID: nil,
                              userID: session.userID, username: "u", lastUsedAt: Date())
        service.activate(account, session: session)
        return service
    }

    @MainActor
    static func signedOutService() -> MusicService {
        MusicService(sources: [.jellyfin: FakeSource()], settings: settings())
    }

    static func ephemeralStubConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return configuration
    }

    static func pngData(color: UIColor = .red, size: CGSize = CGSize(width: 8, height: 8)) -> Data {
        UIGraphicsImageRenderer(size: size).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}

// MARK: - Models

struct LegacyMetadataTests {
    /// Metadata written by earlier versions (with raw image URLs) still decodes.
    @Test func decodesMetadataWithImageURLs() throws {
        let json = """
        {"album": {"id": "a1", "name": "Album", "artistName": "Artist", "year": 2001,
                   "imageUrl": "http://h/Items/a1/Images/Primary", "songCount": 2, "imageTag": "tag9"},
         "songs": [{"id": "s1", "name": "Song", "artistName": "Artist", "albumName": "Album", "albumId": "a1",
                    "duration": 61.5, "trackNumber": 1, "discNumber": 1, "imageUrl": "http://h/x", "mediaTag": "e1"}]}
        """
        let metadata = try JSONDecoder().decode(AlbumMetadata.self, from: Data(json.utf8))
        #expect(metadata.album.artworkRevision == "tag9")
        #expect(metadata.album.year == 2001)
        #expect(metadata.songs.first?.mediaTag == "e1")
        #expect(metadata.songs.first?.duration == 61.5)
    }

    @Test func encodesRevisionUnderLegacyKey() throws {
        let data = try JSONEncoder().encode(Album(id: "a", name: "n", artistName: "x", artworkRevision: "r1"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["imageTag"] as? String == "r1")
        #expect(json["imageUrl"] == nil)
    }
}

// MARK: - MediaStore

@MainActor
struct MediaStoreTests {
    @Test func indexesExistingFilesAndTracksChanges() throws {
        let root = TestEnvironment.temporaryDirectory()
        let songs = root.appendingPathComponent("songs", isDirectory: true)
        try FileManager.default.createDirectory(at: songs, withIntermediateDirectories: true)
        try Data("a".utf8).write(to: songs.appendingPathComponent("s1.m4a"))
        try Data("b".utf8).write(to: songs.appendingPathComponent("s2.flac"))

        let store = MediaStore(rootDirectory: root)
        #expect(store.cachedSongIDs == ["s1", "s2"])
        #expect(store.cachedFileURL(for: "s2")?.lastPathComponent == "s2.flac")

        let version = store.cachedContentVersion
        let newFile = store.destinationURL(songID: "s3", fileExtension: "mp3")
        try Data("c".utf8).write(to: newFile)
        store.registerCachedFile(newFile, songID: "s3")
        #expect(store.isCached(songID: "s3"))
        #expect(store.cachedContentVersion == version + 1)

        let removed = store.removeCachedSongs(["s1", "s3", "missing"])
        #expect(removed == ["s1", "s3"])
        #expect(!FileManager.default.fileExists(atPath: newFile.path))
        #expect(store.cachedSongIDs == ["s2"])
        #expect(store.cachedContentVersion == version + 2)
    }

    @Test func metadataRoundTripAndListing() throws {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let metadata = AlbumMetadata(album: TestData.album("a1"), songs: [TestData.song("s1", album: "a1")])
        try store.saveAlbumMetadata(metadata)
        #expect(store.loadAlbumMetadata(albumID: "a1")?.songs.map(\.id) == ["s1"])
        #expect(store.albumIDsWithMetadata() == ["a1"])
        store.deleteAlbumMetadata(albumID: "a1")
        #expect(store.loadAlbumMetadata(albumID: "a1") == nil)
    }

    @Test func measuresStorageByCategory() async throws {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        func write(_ bytes: Int, to url: URL) throws { try Data(count: bytes).write(to: url) }
        try write(100, to: store.destinationURL(songID: "pinnedSong", fileExtension: "m4a"))
        try write(40, to: store.destinationURL(songID: "cachedSong", fileExtension: "m4a"))
        try write(7, to: store.metadataURL(albumID: "pinnedAlbum"))
        try write(9, to: store.metadataURL(albumID: "otherAlbum"))
        try write(11, to: store.artworkURL(albumID: "pinnedAlbum"))
        try write(13, to: store.artworkURL(albumID: "otherAlbum"))

        let usage = await store.storageUsage(pinnedAlbumIDs: ["pinnedAlbum"], pinnedSongIDs: ["pinnedSong"])
        #expect(usage.downloadedBytes == 100 + 7 + 11)
        #expect(usage.cachedAudioBytes == 40)
        #expect(usage.artworkBytes == 13)

        store.deleteArtwork(exceptAlbumIDs: ["pinnedAlbum"])
        #expect(store.hasArtwork(albumID: "pinnedAlbum"))
        #expect(!store.hasArtwork(albumID: "otherAlbum"))
    }
}

// MARK: - Downloader

@MainActor
struct DownloaderTests {
    private func makeDownloader(host: String) async throws -> (Downloader, MediaStore) {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let service = try await TestEnvironment.signedInService(host: host)
        return (Downloader(musicService: service, mediaStore: store, configuration: TestEnvironment.ephemeralStubConfiguration()), store)
    }

    @Test func downloadsCachesAndNamesFileByMimeType() async throws {
        let host = "dl-basic.test"
        StubURLProtocol.register(host: host) { _ in .init(body: Data("audio".utf8), headers: ["Content-Type": "audio/flac"]) }
        let (downloader, store) = try await makeDownloader(host: host)

        let url = try await downloader.download(TestData.song("s1"))
        #expect(url.lastPathComponent == "s1.flac")
        #expect(try Data(contentsOf: url) == Data("audio".utf8))
        #expect(store.cachedFileURL(for: "s1") == url)
        #expect(downloader.activeSongIDs.isEmpty)

        // Cached: no second request.
        _ = try await downloader.download(TestData.song("s1"))
        #expect(StubURLProtocol.recordedRequests(host: host).count == 1)
    }

    @Test func concurrentRequestsShareOneDownload() async throws {
        let host = "dl-coalesce.test"
        StubURLProtocol.register(host: host) { _ in
            Thread.sleep(forTimeInterval: 0.3)
            return .init(body: Data("x".utf8))
        }
        let (downloader, _) = try await makeDownloader(host: host)
        let song = TestData.song("s1")

        async let first = downloader.download(song)
        async let second = downloader.download(song)
        let (a, b) = try await (first, second)
        #expect(a == b)
        #expect(StubURLProtocol.recordedRequests(host: host).count == 1)
    }

    @Test func cancellingOneWaiterKeepsTheDownloadForOthers() async throws {
        let host = "dl-cancel-one.test"
        StubURLProtocol.register(host: host) { _ in
            Thread.sleep(forTimeInterval: 0.5)
            return .init(body: Data("x".utf8))
        }
        let (downloader, store) = try await makeDownloader(host: host)
        let song = TestData.song("s1")

        let cancelled = Task { try await downloader.download(song) }
        let kept = Task { try await downloader.download(song) }
        try await Task.sleep(for: .milliseconds(100))
        cancelled.cancel()

        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        let url = try await kept.value
        #expect(store.cachedFileURL(for: "s1") == url)
    }

    @Test func cancelStopsDownloadAndFailsEveryWaiter() async throws {
        let host = "dl-cancel-all.test"
        StubURLProtocol.register(host: host) { _ in
            Thread.sleep(forTimeInterval: 0.5)
            return .init(body: Data("x".utf8))
        }
        let (downloader, store) = try await makeDownloader(host: host)
        let song = TestData.song("s1")

        let first = Task { try await downloader.download(song) }
        let second = Task { try await downloader.download(song) }
        try await Task.sleep(for: .milliseconds(100))
        downloader.cancel(songID: "s1")

        await #expect(throws: CancellationError.self) { _ = try await first.value }
        await #expect(throws: CancellationError.self) { _ = try await second.value }
        #expect(downloader.activeSongIDs.isEmpty)
        try await Task.sleep(for: .milliseconds(600))
        #expect(!store.isCached(songID: "s1"))
    }

    @Test func httpErrorFailsWithoutCaching() async throws {
        let host = "dl-404.test"
        StubURLProtocol.register(host: host) { _ in .init(statusCode: 404, body: Data("not found".utf8)) }
        let (downloader, store) = try await makeDownloader(host: host)

        await #expect(throws: DownloadError.httpStatus(404)) {
            _ = try await downloader.download(TestData.song("s1"))
        }
        #expect(!store.isCached(songID: "s1"))
        #expect(downloader.activeSongIDs.isEmpty)
    }

    @Test func signedOutDownloadFailsUnlessCached() async throws {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let service = TestEnvironment.signedOutService()
        let downloader = Downloader(musicService: service, mediaStore: store, configuration: TestEnvironment.ephemeralStubConfiguration())
        await #expect(throws: DownloadError.noRequest) {
            _ = try await downloader.download(TestData.song("s1"))
        }
        let file = store.destinationURL(songID: "s1", fileExtension: "m4a")
        try Data("x".utf8).write(to: file)
        store.registerCachedFile(file, songID: "s1")
        #expect(try await downloader.download(TestData.song("s1")) == file)
    }

    @Test func mimeTypeExtensions() {
        #expect(Downloader.fileExtension(forMimeType: "audio/mpeg") == "mp3")
        #expect(Downloader.fileExtension(forMimeType: "AUDIO/FLAC") == "flac")
        #expect(Downloader.fileExtension(forMimeType: "application/octet-stream") == "m4a")
    }
}

// MARK: - ArtworkLoader

@MainActor
struct ArtworkLoaderTests {
    @Test func loadsStoredArtworkWithoutNetwork() async throws {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        try TestEnvironment.pngData().write(to: store.artworkURL(albumID: "a1"))
        let service = TestEnvironment.signedOutService()
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())

        let image = await loader.image(for: "a1")
        #expect(image != nil)
        #expect(loader.cachedImage(for: "a1") != nil)
    }

    @Test func fetchesPersistsAndCoalesces() async throws {
        let host = "art-fetch.test"
        let png = TestEnvironment.pngData()
        StubURLProtocol.register(host: host) { _ in
            Thread.sleep(forTimeInterval: 0.2)
            return .init(body: png, headers: ["Content-Type": "image/png"])
        }
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let service = try await TestEnvironment.signedInService(host: host)
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())

        async let first = loader.image(for: "a1")
        async let second = loader.image(for: "a1")
        let images = await [first, second]
        #expect(images.allSatisfy { $0 != nil })
        #expect(StubURLProtocol.recordedRequests(host: host).count == 1)
        #expect(store.hasArtwork(albumID: "a1"))
    }

    @Test func invalidateDeletesAndBumpsGeneration() async throws {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        try TestEnvironment.pngData().write(to: store.artworkURL(albumID: "a1"))
        let service = TestEnvironment.signedOutService()
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())
        _ = await loader.image(for: "a1")

        loader.invalidate(albumID: "a1")
        #expect(loader.generation(for: "a1") == 1)
        #expect(loader.cachedImage(for: "a1") == nil)
        #expect(!store.hasArtwork(albumID: "a1"))
        // Signed out with no stored file: nothing to load.
        #expect(await loader.image(for: "a1") == nil)
    }

    @Test func rejectsNonImageResponses() async throws {
        let host = "art-bad.test"
        StubURLProtocol.register(host: host) { _ in .init(body: Data("<html>".utf8)) }
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let service = try await TestEnvironment.signedInService(host: host)
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())
        #expect(await loader.image(for: "a1") == nil)
        #expect(!store.hasArtwork(albumID: "a1"))
    }

    @Test func showsButDoesNotPersistNoStoreArtwork() async throws {
        let host = "art-nostore.test"
        let png = TestEnvironment.pngData()
        StubURLProtocol.register(host: host) { _ in
            .init(body: png, headers: ["Content-Type": "image/png", "Cache-Control": "no-cache, no-store"])
        }
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let service = try await TestEnvironment.signedInService(host: host)
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())
        #expect(await loader.image(for: "a1") != nil)
        #expect(!store.hasArtwork(albumID: "a1"))
    }
}

struct AsyncLimiterTests {
    @Test func neverExceedsLimit() async {
        let limiter = AsyncLimiter(limit: 2)
        let counter = ConcurrencyCounter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    await limiter.run {
                        await counter.enter()
                        try? await Task.sleep(for: .milliseconds(20))
                        await counter.exit()
                    }
                }
            }
        }
        #expect(await counter.maximum == 2)
    }
}

actor ConcurrencyCounter {
    private(set) var current = 0
    private(set) var maximum = 0
    func enter() { current += 1; maximum = max(maximum, current) }
    func exit() { current -= 1 }
}

// MARK: - LibraryStore rules

struct LibraryRulesTests {
    @Test func offlineAvailability() {
        let albums = [TestData.album("pinned"), TestData.album("partial"), TestData.album("none")]
        let songs = ["pinned": [TestData.song("p1", album: "pinned")],
                     "partial": [TestData.song("c1", album: "partial"), TestData.song("c2", album: "partial")],
                     "none": [TestData.song("n1", album: "none")]]
        let result = OfflineAvailability.compute(albums: albums, pinned: ["pinned"], cachedSongIDs: ["c2"]) {
            songs[$0] ?? []
        }
        #expect(result.albums.map(\.id) == ["pinned", "partial"])
        #expect(result.albumsWithCachedSongs == ["partial"])
    }

    @Test func artworkChangeRules() {
        let withRevision = Album(id: "a", name: "n", artistName: "x", artworkRevision: "r2")
        let oldRevision = Album(id: "a", name: "n", artistName: "x", artworkRevision: "r1")
        let noRevision = Album(id: "a", name: "n", artistName: "x")
        #expect(LibraryStore.artworkChanged(from: oldRevision, to: withRevision, hasStoredArtwork: true))
        #expect(!LibraryStore.artworkChanged(from: withRevision, to: withRevision, hasStoredArtwork: true))
        // A source that stops reporting a revision doesn't throw away artwork.
        #expect(!LibraryStore.artworkChanged(from: oldRevision, to: noRevision, hasStoredArtwork: true))
        // No previous metadata: stored artwork of unknown revision is replaced.
        #expect(LibraryStore.artworkChanged(from: nil, to: withRevision, hasStoredArtwork: true))
        #expect(!LibraryStore.artworkChanged(from: nil, to: withRevision, hasStoredArtwork: false))
        #expect(!LibraryStore.artworkChanged(from: nil, to: noRevision, hasStoredArtwork: true))
    }

    @Test func mediaChangeRules() {
        func song(tag: String?, duration: TimeInterval?) -> Song {
            Song(id: "s", name: "n", artistName: "a", albumName: "al", albumID: "a",
                 duration: duration, trackNumber: nil, discNumber: nil, mediaTag: tag)
        }
        #expect(LibraryStore.mediaChanged(from: song(tag: "e1", duration: 10), to: song(tag: "e2", duration: 10)))
        #expect(!LibraryStore.mediaChanged(from: song(tag: "e1", duration: 10), to: song(tag: "e1", duration: 10)))
        #expect(LibraryStore.mediaChanged(from: song(tag: nil, duration: 10), to: song(tag: "e1", duration: 11)))
        #expect(!LibraryStore.mediaChanged(from: song(tag: nil, duration: 10), to: song(tag: "e1", duration: 10)))
    }
}

// MARK: - LibraryStore behavior

@MainActor
struct LibraryStoreTests {
    private func makeLibrary() -> LibraryStore {
        let root = TestEnvironment.temporaryDirectory()
        let store = MediaStore(rootDirectory: root)
        let settings = TestEnvironment.settings()
        let service = MusicService(sources: [.jellyfin: FakeSource()], settings: settings)
        return LibraryStore(
            musicService: service,
            mediaStore: store,
            downloader: Downloader(musicService: service, mediaStore: store, configuration: TestEnvironment.ephemeralStubConfiguration()),
            artworkLoader: ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession()),
            libraryIndex: LibraryIndex(storageDirectory: root),
            settings: settings
        )
    }

    @Test func recentlyPlayedMovesToFrontAndCapsAt100() {
        let library = makeLibrary()
        library.reorderRecentlyPlayed([])
        for index in 0..<105 {
            library.addToRecentlyPlayed(albumID: "a\(index)")
        }
        #expect(library.recentlyPlayedAlbumIDs.count == 100)
        #expect(library.recentlyPlayedAlbumIDs.first == "a104")
        library.addToRecentlyPlayed(albumID: "a50")
        #expect(library.recentlyPlayedAlbumIDs.first == "a50")
        #expect(library.recentlyPlayedAlbumIDs.filter { $0 == "a50" }.count == 1)
        library.removeFromRecentlyPlayed(albumID: "a50")
        #expect(!library.recentlyPlayedAlbumIDs.contains("a50"))
        #expect(library.settings.recentlyPlayedAlbumIDs == library.recentlyPlayedAlbumIDs)
    }

    @Test func savingMetadataBroadcastsAndRemovesStaleCachedMediaOnRefreshFailure() async throws {
        let library = makeLibrary()
        let album = TestData.album("a1")
        let song = Song(id: "s1", name: "n", artistName: "a", albumName: "Album a1", albumID: "a1",
                        duration: 10, trackNumber: 1, discNumber: 1, mediaTag: "e1")
        library.saveAlbumMetadata(album: album, songs: [song], updateIndex: false, refreshCachedMedia: false)

        let file = library.mediaStore.destinationURL(songID: "s1", fileExtension: "m4a")
        try Data("x".utf8).write(to: file)
        library.mediaStore.registerCachedFile(file, songID: "s1")

        var changes = library.changes.stream().makeAsyncIterator()
        let changedSong = Song(id: "s1", name: "n", artistName: "a", albumName: "Album a1", albumID: "a1",
                               duration: 10, trackNumber: 1, discNumber: 1, mediaTag: "e2")
        library.saveAlbumMetadata(album: album, songs: [changedSong], updateIndex: false, refreshCachedMedia: true)
        #expect(await changes.next() == .albumMetadata("a1"))

        // Signed out, so the re-download fails and the stale file is removed.
        for _ in 0..<50 where library.isCached(songID: "s1") {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!library.isCached(songID: "s1"))
    }
}
