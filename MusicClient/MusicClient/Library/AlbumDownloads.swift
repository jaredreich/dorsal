import Foundation
import Observation

@MainActor
@Observable
final class AlbumDownloads {
    private(set) var pinnedAlbumIDs: Set<String>
    private(set) var downloadingAlbumIDs: Set<String> = []
    private(set) var queuedSongIDs: Set<String> = []

    @ObservationIgnored var onPinsChanged: (() -> Void)?
    @ObservationIgnored var onActivityChanged: (() -> Void)?

    @ObservationIgnored private let downloader: Downloader
    @ObservationIgnored private let mediaStore: MediaStore
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private var remainingSongIDs: [String: Set<String>] = [:]
    @ObservationIgnored private var queue: [(album: Album, songs: [Song])] = []
    @ObservationIgnored private var isProcessing = false
    @ObservationIgnored private var generation = 0

    init(downloader: Downloader, mediaStore: MediaStore, settings: AppSettings) {
        self.downloader = downloader
        self.mediaStore = mediaStore
        self.settings = settings
        pinnedAlbumIDs = settings.pinnedAlbumIDs
    }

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

    func isDownloading(songID: String) -> Bool {
        downloader.isDownloading(songID: songID) || queuedSongIDs.contains(songID)
    }


    func download(_ album: Album, songs: [Song]) {
        let uncachedSongIDs = Set(songs.filter { !mediaStore.isCached(songID: $0.id) }.map(\.id))
        if uncachedSongIDs.isEmpty {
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
        queuedSongIDs.formUnion(remainingSongIDs[album.id] ?? [])
        onActivityChanged?()

        let startGeneration = generation
        Task { [weak self] in
            var didFail = false
            for song in songs {
                guard let self, self.generation == startGeneration,
                      self.downloadingAlbumIDs.contains(album.id) else { break }
                do {
                    _ = try await self.downloader.download(song)
                    guard self.generation == startGeneration else { break }
                    self.queuedSongIDs.remove(song.id)
                } catch is CancellationError {
                    break
                } catch {
                    guard self.generation == startGeneration,
                          self.downloadingAlbumIDs.contains(album.id) else { break }
                    Log.library.error("Downloading album \(album.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                    didFail = true
                    break
                }
            }
            guard let self else { return }
            if self.generation == startGeneration {
                let skipped: Set<String>
                if didFail {
                    let remaining = self.remainingSongIDs[album.id] ?? []
                    self.remainingSongIDs[album.id] = nil
                    self.downloadingAlbumIDs.remove(album.id)
                    skipped = self.queuedSongIDs.intersection(remaining)
                } else {
                    skipped = Set(songs.map(\.id)).intersection(self.queuedSongIDs)
                }
                if !skipped.isEmpty {
                    self.queuedSongIDs.subtract(skipped)
                    self.onActivityChanged?()
                }
            }
            self.isProcessing = false
            self.processNext()
        }
    }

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
