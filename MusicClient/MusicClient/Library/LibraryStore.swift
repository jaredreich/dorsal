import Foundation
import Intents
import Observation

/// What changed in the library; delivered to non-view observers (CarPlay).
enum LibraryChange: Equatable, Sendable {
    /// The album list changed.
    case albums
    /// The set of albums available offline changed.
    case offlineAlbums
    case recentlyPlayed
    /// Cached songs or in-flight downloads changed.
    case downloads
    /// A sync rewrote this album's metadata (songs, artwork, revisions).
    case albumMetadata(String)
}

/// The library as the app sees it: albums, offline availability, and the
/// parts that change it (syncing, album downloads, Recently Played).
///
/// Source-neutral: talks to the backend only through `MusicService`, and to
/// the disk only through `MediaStore` and `LibraryIndex`. Views and CarPlay
/// use this type; the parts it's built from are:
/// - `LibrarySync`: full and quick sync, the song index;
/// - `AlbumDownloads`: downloaded (pinned) albums and the album download queue;
/// - `RecentlyPlayedList`;
/// - `SiriVocabulary`.
@MainActor
@Observable
final class LibraryStore {
    private(set) var albums: [Album] = []
    /// Albums available offline (downloaded, or with at least one cached song).
    private(set) var offlineAlbums: [Album] = []
    /// Albums that aren't downloaded but have at least one cached song.
    private(set) var albumsWithCachedSongs: Set<String> = []

    /// Changes for non-view observers.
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

    /// The album list from the most recent full sync, merged over cached
    /// metadata by `loadCachedAlbums()`. Cleared on sign-out.
    @ObservationIgnored private var serverAlbums: [Album] = []
    @ObservationIgnored private var offlineRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var observationTasks: [Task<Void, Never>] = []
    /// Incremented when the library switches accounts; background refreshes
    /// of cached songs stop.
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
            // Signing out drops the server album list.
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

    // MARK: - Accounts

    /// Drops everything belonging to the previous account and loads the active
    /// account's library. Called after the storage roots and settings have
    /// switched.
    func reloadForActiveAccount() {
        generation += 1
        offlineRefreshTask?.cancel()
        serverAlbums = []
        syncing.reset()
        albumDownloads.reset()
        recentlyPlayed.reload()
        siriVocabulary.reset()
        offlineAlbums = []
        albumsWithCachedSongs = []

        loadCachedAlbums()
        changes.send(.albums)
        changes.send(.recentlyPlayed)
        changes.send(.offlineAlbums)
        changes.send(.downloads)
    }

    // MARK: - Sync status (from `syncing`)

    var isSyncing: Bool { syncing.isSyncing }
    var albumSyncProgress: Double { syncing.albumProgress }
    var songsIndexState: SongsIndexState { syncing.songsIndexState }
    var lastSyncDate: Date? { syncing.lastSyncDate }
    var lastIndexedDate: Date? { syncing.lastIndexedDate }

    func sync() async throws { try await syncing.sync() }
    func quickSync() async throws { try await syncing.quickSync() }

    // MARK: - Sync results

    /// A full sync's album list: replaces the albums and removes what the
    /// server no longer has.
    func applyFullAlbumList(_ fetchedAlbums: [Album]) {
        serverAlbums = fetchedAlbums
        setAlbums(fetchedAlbums)
        libraryIndex.replaceAlbums(fetchedAlbums)
        removeStaleAlbums(serverAlbumIDs: Set(fetchedAlbums.map(\.id)))
    }

    /// A quick sync's changed albums: adds and updates.
    func applyChangedAlbums(_ changedAlbums: [Album]) {
        var albumsByID = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for album in changedAlbums {
            albumsByID[album.id] = album
        }
        setAlbums(Array(albumsByID.values))
        libraryIndex.replaceAlbums(albums)
    }

    /// Every song on the server: rewrites each album's song list.
    func applyAllSongs(_ allSongs: [Song]) {
        let songsByAlbum = Dictionary(grouping: allSongs) { $0.albumID }
        for album in albums {
            if let songs = songsByAlbum[album.id] {
                saveAlbumMetadata(album: album, songs: songs, updateIndex: false, refreshCachedMedia: true)
            }
        }
        siriVocabulary.donateArtists(of: albums)
    }

    /// Removes everything on disk for albums that are no longer on the server.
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

    // MARK: - Albums

    /// Reloads albums from cached metadata, with the last server list on top.
    func loadCachedAlbums() {
        var albumsByID: [String: Album] = [:]
        for album in libraryIndex.albums {
            albumsByID[album.id] = album
        }
        // Server albums take precedence.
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

    /// Albums for a filter, in the order that filter shows them.
    func filteredAlbums(for filter: FilterOption) -> [Album] {
        switch filter {
        case .library:
            return albums.sorted(by: Album.standardSort)
        case .latestAdded:
            // Most recent first; albums without a date go last.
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
            // Recency order.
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

    // MARK: - Search

    /// IDs of albums that match `query` only through one of their songs.
    /// Searches the index off the main thread.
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

    // MARK: - Offline availability

    /// Recomputes offline albums off the main actor. Coalesces bursts of changes.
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
        if result.albumsWithCachedSongs != albumsWithCachedSongs {
            albumsWithCachedSongs = result.albumsWithCachedSongs
        }
    }

    // MARK: - Album metadata

    /// Saves an album's metadata and reacts to what changed: replaces artwork
    /// whose revision changed and, with `refreshCachedMedia`, re-downloads
    /// cached songs whose media changed.
    ///
    /// Pass `updateIndex: false` during batch syncs and rebuild the album index
    /// once afterwards.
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

    /// Whether stored artwork must be replaced. With no previous metadata the
    /// stored file's revision is unknown, so any stored artwork is replaced when
    /// the album has artwork.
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
        Task {
            for song in songs where generation == startGeneration {
                do {
                    // The old file stays until the new one arrives, so an
                    // enqueued decoder never loses its source.
                    _ = try await downloader.download(song, force: true)
                } catch {
                    mediaStore.removeCachedSongs([song.id])
                }
            }
        }
    }

    // MARK: - Playback

    /// Makes sure the song's album metadata and artwork exist, then returns the
    /// song's local file, downloading it first if needed.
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

    // MARK: - Recently played (from `recentlyPlayed`)

    var recentlyPlayedAlbumIDs: [String] { recentlyPlayed.albumIDs }

    func addToRecentlyPlayed(albumID: String) { recentlyPlayed.add(albumID) }
    func removeFromRecentlyPlayed(albumID: String) { recentlyPlayed.remove(albumID) }
    func reorderRecentlyPlayed(_ albumIDs: [String]) { recentlyPlayed.reorder(albumIDs) }
    func clearRecentlyPlayed() { recentlyPlayed.clear() }

    // MARK: - Downloads (from `albumDownloads`)

    var pinnedAlbumIDs: Set<String> { albumDownloads.pinnedAlbumIDs }
    var downloadingAlbumIDs: Set<String> { albumDownloads.downloadingAlbumIDs }

    func isPinned(albumID: String) -> Bool {
        albumDownloads.isPinned(albumID)
    }

    func isCached(songID: String) -> Bool {
        mediaStore.isCached(songID: songID)
    }

    /// Whether the song is downloading or waiting in an album download.
    func isDownloading(songID: String) -> Bool {
        albumDownloads.isDownloading(songID: songID)
    }

    /// Fraction of the album's songs that are cached.
    func downloadProgress(albumID: String) -> Double {
        let songs = songs(forAlbumID: albumID)
        guard !songs.isEmpty else { return 0 }
        let cached = songs.filter { mediaStore.isCached(songID: $0.id) }.count
        return Double(cached) / Double(songs.count)
    }

    /// Downloads every song of the album and pins it once all are cached.
    func downloadAlbum(_ album: Album, songs: [Song]) {
        saveAlbumMetadata(album: album, songs: songs, updateIndex: true, refreshCachedMedia: false)
        artworkLoader.prefetch(albumID: album.id)
        albumDownloads.download(album, songs: songs)
    }

    func cancelAlbumDownload(albumID: String) {
        albumDownloads.cancel(albumID: albumID)
    }

    /// Un-downloads the album: its songs become ordinary cache.
    func removeDownload(albumID: String) {
        albumDownloads.remove(albumID: albumID)
    }

    func removeAllDownloads() {
        albumDownloads.removeAll()
    }

    // MARK: - Cache

    /// Songs that belong to downloaded or downloading albums.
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

    /// Deletes a cached song unless it belongs to a downloaded album.
    func deleteCachedSong(songID: String) {
        guard !protectedSongIDs().contains(songID) else { return }
        mediaStore.removeCachedSongs([songID])
    }

    /// Deletes every cached song that isn't part of a downloaded album.
    func clearCache() {
        mediaStore.removeCachedSongs(mediaStore.cachedSongIDs.subtracting(pinnedSongIDs()))
    }

    /// Deletes artwork of albums that aren't downloaded.
    func clearArtworkCache() {
        mediaStore.deleteArtwork(exceptAlbumIDs: albumDownloads.pinnedAlbumIDs)
        artworkLoader.clearMemory()
    }

    func storageUsage() async -> StorageUsage {
        await mediaStore.storageUsage(pinnedAlbumIDs: albumDownloads.pinnedAlbumIDs, pinnedSongIDs: pinnedSongIDs())
    }
}
