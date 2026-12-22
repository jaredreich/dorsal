import Foundation
import Intents
import Observation

enum LibraryChange: Equatable, Sendable {
    case albums
    case offlineAlbums
    case recentlyPlayed
    case downloads
    case albumMetadata(String)
}

@MainActor
@Observable
final class LibraryStore {
    private(set) var albums: [Album] = []
    private(set) var offlineAlbums: [Album] = []
    private(set) var albumCacheStates: [String: AlbumCacheState] = [:]

    @ObservationIgnored let changes = ChangeBroadcaster<LibraryChange>()

    @ObservationIgnored let syncing: LibrarySync
    @ObservationIgnored let albumDownloads: AlbumDownloads
    @ObservationIgnored let recentlyPlayed: RecentlyPlayedList
    @ObservationIgnored private let siriVocabulary = SiriVocabulary()

    @ObservationIgnored let musicService: MusicService
    @ObservationIgnored let mediaStore: MediaStore
    @ObservationIgnored let downloader: Downloader
    @ObservationIgnored let artworkLoader: ArtworkLoader
    @ObservationIgnored let libraryIndex: LibraryIndex
    @ObservationIgnored let settings: AppSettings

    @ObservationIgnored private var serverAlbums: [Album] = []
    @ObservationIgnored private var offlineRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var observationTasks: [Task<Void, Never>] = []
    /// Incremented on account switch so old background refreshes stop.
    @ObservationIgnored private var generation = 0

    init(musicService: MusicService,
         mediaStore: MediaStore,
         downloader: Downloader,
         artworkLoader: ArtworkLoader,
         libraryIndex: LibraryIndex,
         settings: AppSettings,
         corruptFiles: CorruptFileSignal? = nil) {
        self.musicService = musicService
        self.mediaStore = mediaStore
        self.downloader = downloader
        self.artworkLoader = artworkLoader
        self.libraryIndex = libraryIndex
        self.settings = settings
        syncing = LibrarySync(musicService: musicService, libraryIndex: libraryIndex, settings: settings)
        albumDownloads = AlbumDownloads(downloader: downloader, mediaStore: mediaStore, settings: settings)
        recentlyPlayed = RecentlyPlayedList(settings: settings)

        syncing.library = self
        albumDownloads.onPinsChanged = { [weak self] in self?.scheduleOfflineRefresh() }
        albumDownloads.onActivityChanged = { [weak self] in self?.changes.send(.downloads) }
        recentlyPlayed.onChange = { [weak self] in self?.changes.send(.recentlyPlayed) }

        observe()
        loadCachedAlbums()
        corruptFiles?.setHandler { [weak self] in
            Task { @MainActor [weak self] in self?.syncing.rebuildAfterDamage() }
        }
    }

    private func observe() {
        let authenticationChanges = musicService.authenticationChanges.stream()
        let cachedContentChanges = mediaStore.cachedContentChanges.stream()
        let downloadActivity = downloader.activityChanges.stream()

        observationTasks = [
            Task { [weak self] in
                for await isAuthenticated in authenticationChanges where !isAuthenticated {
                    self?.serverAlbums = []
                    self?.setAlbums([])
                }
            },
            Task { [weak self] in
                for await _ in cachedContentChanges {
                    guard let self else { return }
                    self.albumDownloads.pinCompletedAlbums()
                    self.scheduleOfflineRefresh()
                    self.changes.send(.downloads)
                }
            },
            Task { [weak self] in
                for await _ in downloadActivity {
                    self?.changes.send(.downloads)
                }
            },
        ]
    }


    func reloadForActiveAccount() {
        generation += 1
        offlineRefreshTask?.cancel()
        serverAlbums = []
        syncing.reset()
        albumDownloads.reset()
        recentlyPlayed.reload()
        siriVocabulary.reset()
        offlineAlbums = []
        albumCacheStates = [:]

        loadCachedAlbums()
        changes.send(.albums)
        changes.send(.recentlyPlayed)
        changes.send(.offlineAlbums)
        changes.send(.downloads)
    }


    var isSyncing: Bool { syncing.isSyncing }
    var albumSyncProgress: Double { syncing.albumProgress }
    var songsIndexState: SongsIndexState { syncing.songsIndexState }
    var lastSyncDate: Date? { syncing.lastSyncDate }
    var lastIndexedDate: Date? { syncing.lastIndexedDate }

    func sync() async throws { try await syncing.sync() }
    func quickSync() async throws { try await syncing.quickSync() }


    func applyFullAlbumList(_ fetchedAlbums: [Album]) {
        serverAlbums = fetchedAlbums
        setAlbums(fetchedAlbums)
        libraryIndex.replaceAlbums(fetchedAlbums)
        removeStaleAlbums(serverAlbumIDs: Set(fetchedAlbums.map(\.id)))
    }

    func applyChangedAlbums(_ changedAlbums: [Album]) {
        var albumsByID = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for album in changedAlbums {
            albumsByID[album.id] = album
        }
        setAlbums(Array(albumsByID.values))
        libraryIndex.replaceAlbums(albums)
    }

    func applyAllSongs(_ allSongs: [Song]) {
        let songsByAlbum = Dictionary(grouping: allSongs) { $0.albumID }
        for album in albums {
            if let songs = songsByAlbum[album.id] {
                saveAlbumMetadata(album: album, songs: songs, updateIndex: false, refreshCachedMedia: true)
            }
        }
        siriVocabulary.donateArtists(of: albums)
    }

    private func removeStaleAlbums(serverAlbumIDs: Set<String>) {
        guard !serverAlbumIDs.isEmpty else { return }
        let staleAlbumIDs = mediaStore.albumIDsWithMetadata().subtracting(serverAlbumIDs)
        guard !staleAlbumIDs.isEmpty else { return }

        var staleSongIDs: [String] = []
        for albumID in staleAlbumIDs {
            // Read song IDs before the metadata goes.
            staleSongIDs += mediaStore.loadAlbumMetadata(albumID: albumID)?.songs.map(\.id) ?? []
            mediaStore.deleteAlbumMetadata(albumID: albumID)
            mediaStore.deleteArtwork(albumID: albumID)
            libraryIndex.invalidateMetadata(albumID: albumID)
        }
        albumDownloads.forget(albumIDs: staleAlbumIDs)
        mediaStore.removeCachedSongs(staleSongIDs)
        for albumID in staleAlbumIDs {
            recentlyPlayed.remove(albumID)
        }
    }


    func loadCachedAlbums() {
        var albumsByID: [String: Album] = [:]
        for album in libraryIndex.albums {
            albumsByID[album.id] = album
        }
        for album in serverAlbums {
            albumsByID[album.id] = album
        }
        setAlbums(Array(albumsByID.values))
    }

    private func setAlbums(_ newAlbums: [Album]) {
        let changed = Set(newAlbums) != Set(albums)
        albums = newAlbums
        if changed {
            changes.send(.albums)
        }
        scheduleOfflineRefresh()
    }

    func filteredAlbums(for filter: FilterOption) -> [Album] {
        switch filter {
        case .library:
            return albums.sorted(by: Album.standardSort)
        case .latestAdded:
            return albums.sorted { album1, album2 in
                guard let date1 = album1.dateAdded, let date2 = album2.dateAdded else {
                    if album1.dateAdded == nil && album2.dateAdded == nil {
                        return false
                    }
                    return album1.dateAdded != nil
                }
                return date1 > date2
            }
        case .recentlyPlayed:
            let albumsByID = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return recentlyPlayed.albumIDs.compactMap { albumsByID[$0] }
        case .offline:
            return offlineAlbums.sorted(by: Album.standardSort)
        }
    }

    func album(id: String) -> Album? {
        albums.first { $0.id == id }
    }

    func songs(forAlbumID albumID: String) -> [Song] {
        libraryIndex.songs(inAlbum: albumID)
    }


    func albumIDsMatchingSongs(query: String) async -> Set<String> {
        guard !query.isEmpty else { return [] }
        let libraryIndex = libraryIndex
        return await Task.detached(priority: .userInitiated) {
            let matchedByName = Set(libraryIndex.albums
                .filter { LibraryIndex.matches($0.name, query) || LibraryIndex.matches($0.artistName, query) }
                .map(\.id))
            return libraryIndex.albumIDsWithSongs(matching: query, excluding: matchedByName)
        }.value
    }

    struct Statistics: Equatable {
        var albumCount = 0
        var songCount = 0
        var totalHours = 0.0
    }

    func statistics() -> Statistics {
        let songs = libraryIndex.songEntries
        return Statistics(
            albumCount: libraryIndex.albums.count,
            songCount: songs.count,
            totalHours: songs.compactMap(\.duration).reduce(0, +) / 3600.0
        )
    }


    func scheduleOfflineRefresh() {
        offlineRefreshTask?.cancel()
        let albums = albums
        let pinned = albumDownloads.pinnedAlbumIDs
        let cached = mediaStore.cachedSongIDs
        let libraryIndex = libraryIndex
        offlineRefreshTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                OfflineAvailability.compute(albums: albums, pinned: pinned, cachedSongIDs: cached) {
                    libraryIndex.songs(inAlbum: $0)
                }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.applyOfflineAvailability(result)
        }
    }

    private func applyOfflineAvailability(_ result: OfflineAvailability) {
        if Set(result.albums) != Set(offlineAlbums) {
            offlineAlbums = result.albums
            changes.send(.offlineAlbums)
        }
        if result.albumCacheStates != albumCacheStates {
            albumCacheStates = result.albumCacheStates
        }
    }


    func saveAlbumMetadata(album: Album, songs: [Song], updateIndex: Bool, refreshCachedMedia: Bool) {
        let existing = mediaStore.loadAlbumMetadata(albumID: album.id)
        let artworkChanged = Self.artworkChanged(
            from: existing?.album,
            to: album,
            hasStoredArtwork: mediaStore.hasArtwork(albumID: album.id)
        )

        var changedCachedSongs: [Song] = []
        if refreshCachedMedia, let existing {
            let oldSongsByID = Dictionary(existing.songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            changedCachedSongs = songs.filter { song in
                guard mediaStore.isCached(songID: song.id), let oldSong = oldSongsByID[song.id] else { return false }
                return Self.mediaChanged(from: oldSong, to: song)
            }
        }

        do {
            try mediaStore.saveAlbumMetadata(AlbumMetadata(album: album, songs: songs))
        } catch {
            Log.library.error("Failed to save album metadata for \(album.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
        libraryIndex.invalidateMetadata(albumID: album.id)

        if updateIndex {
            libraryIndex.updateAlbum(album)
        }

        if artworkChanged {
            artworkLoader.invalidate(albumID: album.id)
            artworkLoader.prefetch(albumID: album.id)
        }

        if refreshCachedMedia {
            changes.send(.albumMetadata(album.id))
        }

        if !changedCachedSongs.isEmpty {
            refreshCachedSongs(changedCachedSongs)
        }
    }

    /// Whether stored artwork matches the album revision; unknown revisions replace it.
    nonisolated static func artworkChanged(from old: Album?, to new: Album, hasStoredArtwork: Bool) -> Bool {
        guard let old else {
            return hasStoredArtwork && new.artworkRevision != nil
        }
        return new.artworkRevision != nil && new.artworkRevision != old.artworkRevision
    }

    nonisolated static func mediaChanged(from old: Song, to new: Song) -> Bool {
        if let oldTag = old.mediaTag, let newTag = new.mediaTag, oldTag != newTag {
            return true
        }
        // Without revisions, a different duration is the best signal.
        return old.duration != new.duration
    }

    private func refreshCachedSongs(_ songs: [Song]) {
        let startGeneration = generation
        Task { [weak self] in
            for song in songs {
                guard let self, self.generation == startGeneration else { return }
                do {
                    // Keep the old file until its replacement arrives for active decoders.
                    _ = try await self.downloader.download(song, force: true)
                } catch is CancellationError {
                    return
                } catch {
                    guard self.generation == startGeneration else { return }
                    self.mediaStore.removeCachedSongs([song.id])
                }
            }
        }
    }


    func prepareForPlayback(_ song: Song) async throws -> URL {
        let album: Album
        var songs: [Song]
        if let existing = mediaStore.loadAlbumMetadata(albumID: song.albumID) {
            album = existing.album
            songs = existing.songs
            if !songs.contains(where: { $0.id == song.id }) {
                songs.append(song)
            }
        } else {
            album = Album(id: song.albumID, name: song.albumName, artistName: song.artistName)
            songs = [song]
        }
        saveAlbumMetadata(album: album, songs: songs, updateIndex: true, refreshCachedMedia: false)
        artworkLoader.prefetch(albumID: song.albumID)

        let url = try await downloader.download(song)
        Log.downloads.debug("Ready for playback: \(song.id, privacy: .public) -> \(url.lastPathComponent, privacy: .public)")
        return url
    }


    var recentlyPlayedAlbumIDs: [String] { recentlyPlayed.albumIDs }

    func addToRecentlyPlayed(albumID: String) { recentlyPlayed.add(albumID) }
    func removeFromRecentlyPlayed(albumID: String) { recentlyPlayed.remove(albumID) }
    func reorderRecentlyPlayed(_ albumIDs: [String]) { recentlyPlayed.reorder(albumIDs) }
    func clearRecentlyPlayed() { recentlyPlayed.clear() }


    var pinnedAlbumIDs: Set<String> { albumDownloads.pinnedAlbumIDs }
    var downloadingAlbumIDs: Set<String> { albumDownloads.downloadingAlbumIDs }

    func isPinned(albumID: String) -> Bool {
        albumDownloads.isPinned(albumID)
    }

    func isCached(songID: String) -> Bool {
        mediaStore.isCached(songID: songID)
    }

    func isDownloading(songID: String) -> Bool {
        albumDownloads.isDownloading(songID: songID)
    }

    func downloadProgress(albumID: String) -> Double {
        let songs = songs(forAlbumID: albumID)
        guard !songs.isEmpty else { return 0 }
        let cached = songs.filter { mediaStore.isCached(songID: $0.id) }.count
        return Double(cached) / Double(songs.count)
    }

    func downloadAlbum(_ album: Album, songs: [Song]) {
        saveAlbumMetadata(album: album, songs: songs, updateIndex: true, refreshCachedMedia: false)
        artworkLoader.prefetch(albumID: album.id)
        albumDownloads.download(album, songs: songs)
    }

    func cancelAlbumDownload(albumID: String) {
        albumDownloads.cancel(albumID: albumID)
    }

    func removeDownload(albumID: String) {
        albumDownloads.remove(albumID: albumID)
    }

    func removeAllDownloads() {
        albumDownloads.removeAll()
    }


    private func protectedSongIDs() -> Set<String> {
        songIDs(inAlbums: albumDownloads.pinnedAlbumIDs.union(albumDownloads.downloadingAlbumIDs))
    }

    private func pinnedSongIDs() -> Set<String> {
        songIDs(inAlbums: albumDownloads.pinnedAlbumIDs)
    }

    private func songIDs(inAlbums albumIDs: Set<String>) -> Set<String> {
        albumIDs.reduce(into: Set<String>()) { songIDs, albumID in
            songIDs.formUnion(songs(forAlbumID: albumID).map(\.id))
        }
    }

    func deleteCachedSong(songID: String) {
        guard !protectedSongIDs().contains(songID) else { return }
        mediaStore.removeCachedSongs([songID])
    }

    func clearCache(rootDirectory: URL? = nil) async {
        let root = rootDirectory ?? mediaStore.rootDirectory
        _ = await mediaStore.removeCachedSongsOffMain(
            mediaStore.cachedSongIDs.subtracting(pinnedSongIDs()),
            rootDirectory: root
        )
    }

    func clearArtworkCache(rootDirectory: URL? = nil) async {
        let root = rootDirectory ?? mediaStore.rootDirectory
        await mediaStore.deleteArtworkOffMain(
            exceptAlbumIDs: albumDownloads.pinnedAlbumIDs,
            rootDirectory: root
        )
        artworkLoader.clearMemory()
    }

    func storageUsage() async -> StorageUsage {
        await mediaStore.storageUsage(pinnedAlbumIDs: albumDownloads.pinnedAlbumIDs, pinnedSongIDs: pinnedSongIDs())
    }
}
