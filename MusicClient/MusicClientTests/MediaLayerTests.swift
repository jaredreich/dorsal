import Dispatch
import Foundation
import Testing
import UIKit
@testable import MusicClient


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


struct MetadataCodingTests {
    @Test func decodesMetadataWithArtworkRevision() throws {
        let json = """
        {"album": {"id": "a1", "name": "Album", "artistName": "Artist", "year": 2001,
                   "songCount": 2, "artworkRevision": "tag9"},
         "songs": [{"id": "s1", "name": "Song", "artistName": "Artist", "albumName": "Album", "albumID": "a1",
                    "duration": 61.5, "trackNumber": 1, "discNumber": 1, "mediaTag": "e1"}]}
        """
        let metadata = try JSONDecoder().decode(AlbumMetadata.self, from: Data(json.utf8))
        #expect(metadata.album.artworkRevision == "tag9")
        #expect(metadata.album.year == 2001)
        #expect(metadata.songs.first?.mediaTag == "e1")
        #expect(metadata.songs.first?.duration == 61.5)
    }

    @Test func encodesRevisionWithoutCompatibilityAliases() throws {
        let data = try JSONEncoder().encode(Album(id: "a", name: "n", artistName: "x", artworkRevision: "r1"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["artworkRevision"] as? String == "r1")
        #expect(json["imageTag"] == nil)
        #expect(json["imageUrl"] == nil)
    }
}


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

        _ = try await downloader.download(TestData.song("s1"))
        #expect(StubURLProtocol.recordedRequests(host: host).count == 1)
    }

    @Test func concurrentRequestsShareOneDownload() async throws {
        let host = "dl-coalesce.test"
        let release = DispatchSemaphore(value: 0)
        StubURLProtocol.register(host: host) { _ in
            release.wait()
            return .init(body: Data("x".utf8))
        }
        defer { release.signal() }
        let (downloader, _) = try await makeDownloader(host: host)
        let song = TestData.song("s1")

        async let first = downloader.download(song)
        async let second = downloader.download(song)
        #expect(await TestWait.until { StubURLProtocol.recordedRequests(host: host).count == 1 })
        for _ in 0..<5 {
            await Task.yield()
        }
        release.signal()
        let (a, b) = try await (first, second)
        #expect(a == b)
        #expect(StubURLProtocol.recordedRequests(host: host).count == 1)
    }

    @Test func cancellingOneWaiterKeepsTheDownloadForOthers() async throws {
        let host = "dl-cancel-one.test"
        let release = DispatchSemaphore(value: 0)
        StubURLProtocol.register(host: host) { _ in
            release.wait()
            return .init(body: Data("x".utf8))
        }
        defer { release.signal() }
        let (downloader, store) = try await makeDownloader(host: host)
        let song = TestData.song("s1")

        let cancelled = Task { try await downloader.download(song) }
        let kept = Task { try await downloader.download(song) }
        #expect(await TestWait.until { StubURLProtocol.recordedRequests(host: host).count == 1 })
        for _ in 0..<5 {
            await Task.yield()
        }
        cancelled.cancel()

        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        release.signal()
        let url = try await kept.value
        #expect(store.cachedFileURL(for: "s1") == url)
    }

    @Test func cancelStopsDownloadAndFailsEveryWaiter() async throws {
        let host = "dl-cancel-all.test"
        let release = DispatchSemaphore(value: 0)
        StubURLProtocol.register(host: host) { _ in
            release.wait()
            return .init(body: Data("x".utf8))
        }
        defer { release.signal() }
        let (downloader, store) = try await makeDownloader(host: host)
        let song = TestData.song("s1")

        let first = Task { try await downloader.download(song) }
        let second = Task { try await downloader.download(song) }
        #expect(await TestWait.until { StubURLProtocol.recordedRequests(host: host).count == 1 })
        for _ in 0..<5 {
            await Task.yield()
        }
        downloader.cancel(songID: "s1")

        await #expect(throws: CancellationError.self) { _ = try await first.value }
        await #expect(throws: CancellationError.self) { _ = try await second.value }
        #expect(downloader.activeSongIDs.isEmpty)
        release.signal()
        try await Task.sleep(for: .milliseconds(100))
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

    @Test func staleCompletionDoesNotCacheIntoAnotherAccount() async throws {
        let host = "dl-account-switch.test"
        let release = DispatchSemaphore(value: 0)
        StubURLProtocol.register(host: host) { _ in
            release.wait()
            return .init(body: Data("audio".utf8), headers: ["Content-Type": "audio/mpeg"])
        }
        let oldRoot = TestEnvironment.temporaryDirectory()
        let newRoot = TestEnvironment.temporaryDirectory()
        let store = MediaStore(rootDirectory: oldRoot)
        let service = try await TestEnvironment.signedInService(host: host)
        let downloader = Downloader(musicService: service, mediaStore: store, configuration: TestEnvironment.ephemeralStubConfiguration())
        defer { release.signal() }

        let download = Task { try await downloader.download(TestData.song("s1")) }
        #expect(await TestWait.until { StubURLProtocol.recordedRequests(host: host).count == 1 })
        let prepared = await MediaStore.prepareRoot(newRoot)
        store.applyPreparedRoot(prepared)
        release.signal()

        await #expect(throws: DownloadError.accountChanged.self) {
            _ = try await download.value
        }
        #expect(!store.isCached(songID: "s1"))
        #expect(!FileManager.default.fileExists(atPath: oldRoot.appendingPathComponent("songs/s1.mp3").path))
        #expect(!FileManager.default.fileExists(atPath: newRoot.appendingPathComponent("songs/s1.mp3").path))
        #expect(downloader.activeSongIDs.isEmpty)
    }

    @Test func mimeTypeExtensions() {
        #expect(Downloader.fileExtension(forMimeType: "audio/mpeg") == "mp3")
        #expect(Downloader.fileExtension(forMimeType: "AUDIO/FLAC") == "flac")
        #expect(Downloader.fileExtension(forMimeType: "application/octet-stream") == "m4a")
    }
}

@MainActor
struct AlbumDownloadsTests {
    @Test func failedSongClearsInProgressAlbumAndKeepsPartialDownloads() async throws {
        let host = "album-download-failure.test"
        StubURLProtocol.register(host: host) { request in
            if request.url?.lastPathComponent == "s1" {
                return .init(body: Data("audio".utf8), headers: ["Content-Type": "audio/mpeg"])
            }
            return .init(statusCode: 500, body: Data())
        }
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let service = try await TestEnvironment.signedInService(host: host)
        let downloader = Downloader(musicService: service, mediaStore: store, configuration: TestEnvironment.ephemeralStubConfiguration())
        let downloads = AlbumDownloads(downloader: downloader, mediaStore: store, settings: TestEnvironment.settings())
        let album = TestData.album("a1")
        let songs = [TestData.song("s1", album: "a1", track: 1), TestData.song("s2", album: "a1", track: 2)]

        downloads.download(album, songs: songs)

        #expect(await TestWait.until { !downloads.downloadingAlbumIDs.contains(album.id) })
        #expect(downloads.queuedSongIDs.isEmpty)
        #expect(!downloads.isPinned(album.id))
        #expect(store.isCached(songID: "s1"))
        #expect(!store.isCached(songID: "s2"))
    }
}


@MainActor
struct ArtworkLoaderTests {
    @Test func loadsStoredArtworkWithoutNetwork() async throws {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let artworkURL = store.artworkURL(albumID: "a1")
        try TestEnvironment.pngData().write(to: artworkURL)
        let service = TestEnvironment.signedOutService()
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())

        let image = await loader.image(for: "a1")
        #expect(image != nil)
        try FileManager.default.removeItem(at: artworkURL)
        #expect(loader.cachedOrStoredImage(for: "a1") != nil)
    }

    @Test func storedArtworkIsAvailableSynchronously() throws {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let artworkURL = store.artworkURL(albumID: "a1")
        let data = TestEnvironment.pngData()
        try data.write(to: artworkURL)
        let service = TestEnvironment.signedOutService()
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())

        let image = loader.cachedOrStoredImage(for: "a1")
        let expected = ArtworkLoader.decodeImage(data: data)

        #expect(image?.cgImage?.width == expected?.cgImage?.width)
        #expect(image?.cgImage?.height == expected?.cgImage?.height)
        #expect(loader.cachedOrStoredImage(for: "") == nil)
        try FileManager.default.removeItem(at: artworkURL)
        #expect(loader.cachedOrStoredImage(for: "a1") != nil)
    }

    @Test func fetchesPersistsAndCoalesces() async throws {
        let host = "art-fetch.test"
        let png = TestEnvironment.pngData()
        let release = DispatchSemaphore(value: 0)
        StubURLProtocol.register(host: host) { _ in
            release.wait()
            return .init(body: png, headers: ["Content-Type": "image/png"])
        }
        defer { release.signal() }
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let service = try await TestEnvironment.signedInService(host: host)
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())

        async let first = loader.image(for: "a1")
        async let second = loader.image(for: "a1")
        #expect(await TestWait.until { StubURLProtocol.recordedRequests(host: host).count == 1 })
        for _ in 0..<5 {
            await Task.yield()
        }
        release.signal()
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
        #expect(loader.cachedOrStoredImage(for: "a1") == nil)
        #expect(!store.hasArtwork(albumID: "a1"))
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


struct LibraryRulesTests {
    @Test func offlineAvailability() {
        let albums = [TestData.album("pinned"), TestData.album("partial"), TestData.album("full"), TestData.album("none")]
        let songs = ["pinned": [TestData.song("p1", album: "pinned")],
                     "partial": [TestData.song("c1", album: "partial"), TestData.song("c2", album: "partial")],
                     "full": [TestData.song("f1", album: "full"), TestData.song("f2", album: "full")],
                     "none": [TestData.song("n1", album: "none")]]
        let result = OfflineAvailability.compute(albums: albums, pinned: ["pinned"],
                                                 cachedSongIDs: ["p1", "c2", "f1", "f2"]) {
            songs[$0] ?? []
        }
        #expect(result.albums.map(\.id) == ["pinned", "partial", "full"])
        #expect(result.albumCacheStates == [
            "pinned": .full,
            "partial": .partial,
            "full": .full,
            "none": .notCached,
        ])
    }

    @Test func artworkChangeRules() {
        let withRevision = Album(id: "a", name: "n", artistName: "x", artworkRevision: "r2")
        let oldRevision = Album(id: "a", name: "n", artistName: "x", artworkRevision: "r1")
        let noRevision = Album(id: "a", name: "n", artistName: "x")
        #expect(LibraryStore.artworkChanged(from: oldRevision, to: withRevision, hasStoredArtwork: true))
        #expect(!LibraryStore.artworkChanged(from: withRevision, to: withRevision, hasStoredArtwork: true))
        #expect(!LibraryStore.artworkChanged(from: oldRevision, to: noRevision, hasStoredArtwork: true))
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

        #expect(await TestWait.until { !library.isCached(songID: "s1") })
    }

    @Test func cancelledMediaRefreshDoesNotRemoveAnotherAccountsCachedSong() async throws {
        let host = "refresh-account-switch.test"
        let release = DispatchSemaphore(value: 0)
        StubURLProtocol.register(host: host) { _ in
            release.wait()
            return .init(statusCode: 500, body: Data())
        }
        defer { release.signal() }

        let rootA = TestEnvironment.temporaryDirectory()
        let rootB = TestEnvironment.temporaryDirectory()
        let store = MediaStore(rootDirectory: rootA)
        let service = try await TestEnvironment.signedInService(host: host)
        let downloader = Downloader(musicService: service, mediaStore: store, configuration: TestEnvironment.ephemeralStubConfiguration())
        let settings = TestEnvironment.settings()
        let library = LibraryStore(
            musicService: service,
            mediaStore: store,
            downloader: downloader,
            artworkLoader: ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession()),
            libraryIndex: LibraryIndex(storageDirectory: rootA),
            settings: settings
        )
        func song(tag: String) -> Song {
            Song(id: "s1", name: "n", artistName: "a", albumName: "Album a1", albumID: "a1",
                 duration: 10, trackNumber: 1, discNumber: 1, mediaTag: tag)
        }
        let album = TestData.album("a1")
        library.saveAlbumMetadata(album: album, songs: [song(tag: "e1")], updateIndex: false, refreshCachedMedia: false)
        let oldFile = store.destinationURL(songID: "s1", fileExtension: "m4a")
        try Data("old".utf8).write(to: oldFile)
        store.registerCachedFile(oldFile, songID: "s1")

        library.saveAlbumMetadata(album: album, songs: [song(tag: "e2")], updateIndex: false, refreshCachedMedia: true)
        #expect(await TestWait.until { StubURLProtocol.recordedRequests(host: host).count == 1 })

        let newRootSongs = rootB.appendingPathComponent("songs", isDirectory: true)
        try FileManager.default.createDirectory(at: newRootSongs, withIntermediateDirectories: true)
        let newFile = newRootSongs.appendingPathComponent("s1.m4a")
        try Data("new".utf8).write(to: newFile)
        let prepared = await MediaStore.prepareRoot(rootB)

        store.applyPreparedRoot(prepared)
        library.reloadForActiveAccount()
        downloader.cancelAll()
        for _ in 0..<20 {
            await Task.yield()
        }

        #expect(store.isCached(songID: "s1"))
        #expect(FileManager.default.fileExists(atPath: newFile.path))
    }
}
