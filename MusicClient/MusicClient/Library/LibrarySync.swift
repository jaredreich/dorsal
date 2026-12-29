import Foundation
import Observation

enum SongsIndexState: Equatable, Sendable {
    case notIndexed
    case indexing(Double)
    case indexed
}

@MainActor
@Observable
final class LibrarySync {
    private(set) var isSyncing = false
    private(set) var albumProgress: Double = 0
    private(set) var songsIndexState: SongsIndexState
    private(set) var lastSyncDate: Date?

    @ObservationIgnored weak var library: LibraryStore?
    @ObservationIgnored private let musicService: MusicService
    @ObservationIgnored private let libraryIndex: LibraryIndex
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var latestSongIndexProgress = 0.0

    init(musicService: MusicService, libraryIndex: LibraryIndex, settings: AppSettings) {
        self.musicService = musicService
        self.libraryIndex = libraryIndex
        self.settings = settings
        songsIndexState = settings.isSongsIndexed ? .indexed : .notIndexed
        lastSyncDate = settings.lastSyncDate
    }

    func reset() {
        generation += 1
        isSyncing = false
        albumProgress = 0
        latestSongIndexProgress = 0
        songsIndexState = settings.isSongsIndexed ? .indexed : .notIndexed
        lastSyncDate = settings.lastSyncDate
    }

    func rebuildAfterDamage() {
        lastSyncDate = nil
        settings.lastSyncDate = nil
        guard musicService.isAuthenticated else { return }
        Task { [weak self] in
            guard let self, !self.isSyncing else { return }
            Log.library.info("Rebuilding the library after a damaged file")
            do {
                try await self.sync()
            } catch {
                Log.library.error("Rebuilding the library failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func checkGeneration(_ expected: Int) throws {
        if generation != expected {
            throw CancellationError()
        }
    }


    func sync() async throws {
        let startGeneration = generation
        isSyncing = true
        songsIndexState = .indexing(0)
        settings.isSongsIndexed = false
        albumProgress = 0
        defer {
            if generation == startGeneration {
                isSyncing = false
                albumProgress = 0
            }
        }

        do {
            let fetchedAlbums = try await musicService.fetchAllAlbums { [weak self] progress in
                self?.albumProgress = progress
            }
            try checkGeneration(startGeneration)
            library?.applyFullAlbumList(fetchedAlbums)

            let now = Date()
            lastSyncDate = now
            settings.lastSyncDate = now

            Task {
                await indexAllSongs(generation: startGeneration)
            }
        } catch {
            if generation == startGeneration {
                songsIndexState = .notIndexed
            }
            throw error
        }
    }

    private func indexAllSongs(generation startGeneration: Int) async {
        let start = Date()
        latestSongIndexProgress = 0
        songsIndexState = .indexing(0)
        let progressTask = ProgressSmoothing.startUpdates(
            actualProgress: { [weak self] in self?.latestSongIndexProgress ?? 0 },
            isCurrent: { [weak self] in self?.generation == startGeneration },
            setProgress: { [weak self] progress in
                self?.songsIndexState = .indexing(progress)
            }
        )
        defer { progressTask.cancel() }

        do {
            let allSongs = try await musicService.fetchAllSongs { [weak self] progress in
                guard let self, self.generation == startGeneration else { return }
                self.latestSongIndexProgress = progress
            }
            try checkGeneration(startGeneration)
            library?.applyAllSongs(allSongs)
            libraryIndex.replaceSongEntries(allSongs.map(SongSearchEntry.init))

            let now = Date()
            settings.lastIndexedDate = now
            settings.isSongsIndexed = true

            try await ProgressSmoothing.waitForMinimumDisplay(since: start)
            try checkGeneration(startGeneration)
            progressTask.cancel()
            songsIndexState = .indexing(1)
            try await Task.sleep(for: ProgressSmoothing.completionHold)
            try checkGeneration(startGeneration)
            songsIndexState = .indexed
        } catch {
            // Another account is active now; its state isn't ours to touch.
            guard generation == startGeneration else { return }
            Log.library.error("Indexing songs failed: \(error.localizedDescription, privacy: .public)")
            settings.isSongsIndexed = false
            settings.lastIndexedDate = nil
            songsIndexState = .notIndexed
        }
    }


    func quickSync() async throws {
        guard let lastSync = lastSyncDate else {
            try await sync()
            return
        }

        let startGeneration = generation
        isSyncing = true
        albumProgress = 0
        defer {
            if generation == startGeneration {
                isSyncing = false
                albumProgress = 0
            }
        }

        let changedAlbums = try await musicService.fetchAlbumsChanged(since: lastSync) { [weak self] progress in
            self?.albumProgress = progress * 0.5
        }
        try checkGeneration(startGeneration)

        let changedSongAlbums = try await musicService.fetchSongAlbumIDsChanged(since: lastSync)
        try checkGeneration(startGeneration)
        let additionalAlbumIDs = Set(changedSongAlbums.values).subtracting(changedAlbums.map(\.id))

        var allChangedAlbums = changedAlbums
        for albumID in additionalAlbumIDs {
            do {
                if let album = try await musicService.fetchAlbum(id: albumID) {
                    allChangedAlbums.append(album)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Log.library.error("Fetching changed album \(albumID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        try checkGeneration(startGeneration)
        library?.applyChangedAlbums(allChangedAlbums)

        for (index, album) in allChangedAlbums.enumerated() {
            let songs = try await musicService.fetchSongs(albumID: album.id)
            try checkGeneration(startGeneration)
            library?.saveAlbumMetadata(album: album, songs: songs, updateIndex: false, refreshCachedMedia: true)
            albumProgress = 0.5 + 0.5 * Double(index + 1) / Double(allChangedAlbums.count)
        }
        if allChangedAlbums.isEmpty {
            albumProgress = 1
        }

        libraryIndex.updateSongEntries(forAlbumIDs: Set(allChangedAlbums.map(\.id)))

        let now = Date()
        lastSyncDate = now
        settings.lastSyncDate = now
        settings.lastIndexedDate = now
        settings.isSongsIndexed = true
        songsIndexState = .indexed
    }
}
