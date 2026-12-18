import Foundation
import Observation

enum SongsIndexState: Equatable, Sendable {
    case notIndexed
    case indexing(Double)
    case indexed
}

/// Syncing the library with the server: the full sync (every album, then the
/// song index in the background), the quick sync (only what changed), and
/// their progress.
///
/// Results go into the library through `LibraryStore`'s sync operations.
/// Every network call is followed by a generation check, so a sync started
/// for one account never writes into another.
@MainActor
@Observable
final class LibrarySync {
    private(set) var isSyncing = false
    private(set) var albumProgress: Double = 0
    private(set) var songsIndexState: SongsIndexState
    private(set) var lastSyncDate: Date?
    private(set) var lastIndexedDate: Date?

    @ObservationIgnored weak var library: LibraryStore?
    @ObservationIgnored private let musicService: MusicService
    @ObservationIgnored private let libraryIndex: LibraryIndex
    @ObservationIgnored private let settings: AppSettings
    /// Incremented when the account changes.
    @ObservationIgnored private var generation = 0

    init(musicService: MusicService, libraryIndex: LibraryIndex, settings: AppSettings) {
        self.musicService = musicService
        self.libraryIndex = libraryIndex
        self.settings = settings
        songsIndexState = settings.isSongsIndexed ? .indexed : .notIndexed
        lastSyncDate = settings.lastSyncDate
        lastIndexedDate = settings.lastIndexedDate
    }

    /// Abandons any running sync and loads the active account's sync state.
    func reset() {
        generation += 1
        isSyncing = false
        albumProgress = 0
        songsIndexState = settings.isSongsIndexed ? .indexed : .notIndexed
        lastSyncDate = settings.lastSyncDate
        lastIndexedDate = settings.lastIndexedDate
    }

    /// Makes the next sync a full rebuild (a stored file was damaged), and
    /// runs it now when signed in. Signed out, it runs on the next sign-in.
    func rebuildAfterDamage() {
        lastSyncDate = nil
        settings.lastSyncDate = nil
        guard musicService.isAuthenticated else { return }
        Task { [weak self] in
            // A sync already running rewrites the files too.
            guard let self, !self.isSyncing else { return }
            Log.library.info("Rebuilding the library after a damaged file")
            try? await self.sync()
        }
    }

    private func checkGeneration(_ expected: Int) throws {
        if generation != expected {
            throw CancellationError()
        }
    }

    // MARK: - Full sync

    /// Rechecks the whole library and removes albums deleted on the server,
    /// then rebuilds the song index in the background.
    func sync() async throws {
        let startGeneration = generation
        isSyncing = true
        songsIndexState = .notIndexed
        settings.isSongsIndexed = false
        albumProgress = 0
        defer {
            if generation == startGeneration {
                isSyncing = false
                albumProgress = 0
            }
        }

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
    }

    private func indexAllSongs(generation startGeneration: Int) async {
        songsIndexState = .indexing(0)
        do {
            let allSongs = try await musicService.fetchAllSongs { [weak self] progress in
                guard let self, self.generation == startGeneration else { return }
                self.songsIndexState = .indexing(progress)
            }
            try checkGeneration(startGeneration)
            library?.applyAllSongs(allSongs)
            libraryIndex.replaceSongEntries(allSongs.map(SongSearchEntry.init))

            let now = Date()
            lastIndexedDate = now
            settings.lastIndexedDate = now
            settings.isSongsIndexed = true
            songsIndexState = .indexed
        } catch {
            // Another account is active now; its state isn't ours to touch.
            guard generation == startGeneration else { return }
            settings.isSongsIndexed = false
            lastIndexedDate = nil
            settings.lastIndexedDate = nil
            songsIndexState = .notIndexed
        }
    }

    // MARK: - Quick sync

    /// Fetches only what changed since the last sync. Falls back to a full sync
    /// when there hasn't been one. Only adds and updates: the source reports
    /// what changed, not what was deleted (a full sync removes those).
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
            if let album = try? await musicService.fetchAlbum(id: albumID) {
                allChangedAlbums.append(album)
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
        lastIndexedDate = now
        settings.lastIndexedDate = now
        settings.isSongsIndexed = true
        songsIndexState = .indexed
    }
}
