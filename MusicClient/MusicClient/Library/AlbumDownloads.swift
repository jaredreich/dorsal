import Observation

/// Downloaded ("pinned") albums and the album download queue. Albums download
/// one at a time, in the order requested, and are pinned once every song is
/// cached; pinned albums' songs survive clearing the cache.
@MainActor
@Observable
final class AlbumDownloads {
    /// Albums the user downloaded.
    private(set) var pinnedAlbumIDs: Set<String>
    /// Albums with a download in progress or queued.
    private(set) var downloadingAlbumIDs: Set<String> = []
    /// Songs waiting in an album download that hasn't reached them yet.
    private(set) var queuedSongIDs: Set<String> = []

    /// Called when the set of pinned albums changes.
    @ObservationIgnored var onPinsChanged: (() -> Void)?
    /// Called when download indicators change.
    @ObservationIgnored var onActivityChanged: (() -> Void)?

    @ObservationIgnored private let downloader: Downloader
    @ObservationIgnored private let mediaStore: MediaStore
    @ObservationIgnored private let settings: AppSettings
    /// Songs each downloading album still needs.
    @ObservationIgnored private var remainingSongIDs: [String: Set<String>] = [:]
    @ObservationIgnored private var queue: [(album: Album, songs: [Song])] = []
    @ObservationIgnored private var isProcessing = false
    /// Incremented on an account switch; a running queue stops.
    @ObservationIgnored private var generation = 0

    init(downloader: Downloader, mediaStore: MediaStore, settings: AppSettings) {
        self.downloader = downloader
        self.mediaStore = mediaStore
        self.settings = settings
        pinnedAlbumIDs = settings.pinnedAlbumIDs
    }

    /// Drops the previous account's downloads and loads the active account's pins.
    func reset() {
        generation += 1
        remainingSongIDs = [:]
        queue = []
        downloadingAlbumIDs = []
        queuedSongIDs = []
        pinnedAlbumIDs = settings.pinnedAlbumIDs
    }

    func isPinned(_ albumID: String) -> Bool {
        pinnedAlbumIDs.contains(albumID)
    }

    /// Whether the song is downloading or waiting in an album download.
    func isDownloading(songID: String) -> Bool {
        downloader.isDownloading(songID: songID) || queuedSongIDs.contains(songID)
    }

    // MARK: - Downloading

    /// Downloads every uncached song of the album, then pins it. The album's
    /// metadata must already be saved.
    func download(_ album: Album, songs: [Song]) {
        let uncachedSongIDs = Set(songs.filter { !mediaStore.isCached(songID: $0.id) }.map(\.id))
        if uncachedSongIDs.isEmpty {
            // Everything is cached already; pin right away.
            pinnedAlbumIDs.insert(album.id)
            savePins()
            return
        }
        remainingSongIDs[album.id] = uncachedSongIDs
        downloadingAlbumIDs.insert(album.id)
        queue.append((album, songs))
        processNext()
    }

    private func processNext() {
        guard !isProcessing, !queue.isEmpty else { return }
        isProcessing = true

        let (album, songs) = queue.removeFirst()
        // Show every remaining song as downloading, not just the current one.
        queuedSongIDs.formUnion(remainingSongIDs[album.id] ?? [])
        onActivityChanged?()

        let startGeneration = generation
        Task {
            for song in songs {
                guard generation == startGeneration, downloadingAlbumIDs.contains(album.id) else { break }
                _ = try? await downloader.download(song)
                queuedSongIDs.remove(song.id)
            }
            // Clear spinners for songs skipped because the download was
            // cancelled or the album was removed part way.
            let skipped = Set(songs.map(\.id)).intersection(queuedSongIDs)
            if !skipped.isEmpty {
                queuedSongIDs.subtract(skipped)
                onActivityChanged?()
            }
            isProcessing = false
            if generation == startGeneration {
                processNext()
            }
        }
    }

    /// Pins albums whose songs have all been cached. Call when the cache changes.
    func pinCompletedAlbums() {
        var didPin = false
        for (albumID, songIDs) in remainingSongIDs where songIDs.allSatisfy({ mediaStore.isCached(songID: $0) }) {
            pinnedAlbumIDs.insert(albumID)
            remainingSongIDs[albumID] = nil
            downloadingAlbumIDs.remove(albumID)
            didPin = true
        }
        if didPin {
            savePins()
        }
    }

    func cancel(albumID: String) {
        // Not started yet: just drop it from the queue.
        queue.removeAll { $0.album.id == albumID }

        guard let songIDs = remainingSongIDs[albumID] else { return }
        for songID in songIDs where !mediaStore.isCached(songID: songID) {
            downloader.cancel(songID: songID)
            queuedSongIDs.remove(songID)
        }
        remainingSongIDs[albumID] = nil
        downloadingAlbumIDs.remove(albumID)
        onActivityChanged?()
    }

    // MARK: - Removing

    /// Un-downloads the album: it's no longer pinned, and its songs become
    /// ordinary cache that "Clear Cache" removes.
    func remove(albumID: String) {
        pinnedAlbumIDs.remove(albumID)
        remainingSongIDs[albumID] = nil
        downloadingAlbumIDs.remove(albumID)
        savePins()
    }

    func removeAll() {
        for albumID in pinnedAlbumIDs {
            remove(albumID: albumID)
        }
    }

    /// Cancels and unpins albums deleted on the server.
    func forget(albumIDs: Set<String>) {
        for albumID in albumIDs {
            cancel(albumID: albumID)
            pinnedAlbumIDs.remove(albumID)
        }
        savePins()
    }

    private func savePins() {
        settings.pinnedAlbumIDs = pinnedAlbumIDs
        onPinsChanged?()
    }
}
