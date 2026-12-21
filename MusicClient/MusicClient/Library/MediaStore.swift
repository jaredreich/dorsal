import Foundation
import Observation
import os

/// The on-disk media layout of the active account: cached audio, album
/// metadata and album artwork.
///
/// Layout (shared with the Siri extension):
///
///     <app group>/Storage/Accounts/<account UUID>/
///       albums.json, songs.json  search index (LibraryIndex)
///       albums/<albumID>.json    album + song metadata
///       albums/<albumID>.jpg     album artwork
///       songs/<songID>.<ext>     cached audio
///
/// Keeps an in-memory index of cached songs so lookups never touch the disk.
@MainActor
@Observable
final class MediaStore {
    private struct Paths: Sendable {
        let root: URL
        var albums: URL { root.appendingPathComponent("albums", isDirectory: true) }
        var songs: URL { root.appendingPathComponent("songs", isDirectory: true) }
    }

    /// Read from URLSession delegate callbacks, so guarded by a lock.
    nonisolated private let paths: OSAllocatedUnfairLock<Paths>

    nonisolated var rootDirectory: URL { paths.withLock { $0.root } }
    nonisolated var albumsDirectory: URL { paths.withLock { $0.albums } }
    nonisolated var songsDirectory: URL { paths.withLock { $0.songs } }

    /// Increments whenever the set of cached songs changes.
    private(set) var cachedContentVersion = 0

    /// Sends after every change to the set of cached songs.
    @ObservationIgnored let cachedContentChanges = ChangeBroadcaster<Void>()

    private var cachedFiles: [String: URL] = [:]
    @ObservationIgnored private let fileManager = FileManager.default

    /// Where damaged metadata files are reported; nil leaves them in place.
    @ObservationIgnored private let corruptFiles: CorruptFileSignal?

    init(rootDirectory: URL, corruptFiles: CorruptFileSignal? = nil) {
        self.corruptFiles = corruptFiles
        paths = OSAllocatedUnfairLock(initialState: Paths(root: rootDirectory))
        prepareDirectories()
        cachedFiles = Self.scanSongs(in: songsDirectory)
    }

    /// Disk work needed before the store can switch to `rootDirectory`.
    /// Prepared off the main actor because scanning a large song cache stalls
    /// the switch transition.
    struct PreparedRoot: Sendable {
        fileprivate let rootDirectory: URL
        fileprivate let cachedFiles: [String: URL]
    }

    nonisolated static func prepareRoot(_ rootDirectory: URL) async -> PreparedRoot {
        await Task.detached(priority: .userInitiated) {
            let fileManager = FileManager.default
            let paths = Paths(root: rootDirectory)
            for directory in [rootDirectory, paths.albums, paths.songs] {
                try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            }
            return PreparedRoot(rootDirectory: rootDirectory, cachedFiles: scanSongs(in: paths.songs))
        }.value
    }

    /// Points the store at a prepared account folder and installs its cache
    /// index without doing file work on the main actor.
    func applyPreparedRoot(_ prepared: PreparedRoot) {
        guard prepared.rootDirectory != rootDirectory else { return }
        paths.withLock { $0 = Paths(root: prepared.rootDirectory) }
        cachedFiles = prepared.cachedFiles
        noteCachedContentChanged()
    }

    private func prepareDirectories() {
        for directory in [rootDirectory, albumsDirectory, songsDirectory] {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    // MARK: - Cached audio

    var cachedSongIDs: Set<String> { Set(cachedFiles.keys) }

    func isCached(songID: String) -> Bool {
        cachedFiles[songID] != nil
    }

    func cachedFileURL(for songID: String) -> URL? {
        cachedFiles[songID]
    }

    /// Records a file the downloader moved into `songsDirectory`.
    func registerCachedFile(_ url: URL, songID: String) {
        cachedFiles[songID] = url
        noteCachedContentChanged()
    }

    /// Deletes cached audio for the given songs. Returns the IDs actually removed.
    @discardableResult
    func removeCachedSongs(_ songIDs: some Sequence<String>) -> Set<String> {
        var removed = Set<String>()
        for songID in songIDs {
            guard let url = cachedFiles[songID] else { continue }
            do {
                try fileManager.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Already gone; drop it from the index anyway.
            } catch {
                Log.downloads.error("Failed to delete cached song \(songID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            cachedFiles[songID] = nil
            removed.insert(songID)
        }
        if !removed.isEmpty {
            noteCachedContentChanged()
        }
        return removed
    }

    /// Where a downloaded song file goes. Safe to call from URLSession delegate
    /// callbacks.
    nonisolated func destinationURL(songID: String, fileExtension: String) -> URL {
        songsDirectory.appendingPathComponent("\(songID).\(fileExtension)")
    }

    private func noteCachedContentChanged() {
        cachedContentVersion += 1
        cachedContentChanges.send(())
    }

    private nonisolated static func scanSongs(in directory: URL) -> [String: URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var files: [String: URL] = [:]
        for url in urls {
            files[url.deletingPathExtension().lastPathComponent] = url
        }
        return files
    }

    // MARK: - Album metadata

    func metadataURL(albumID: String) -> URL {
        albumsDirectory.appendingPathComponent("\(albumID).json")
    }

    func loadAlbumMetadata(albumID: String) -> AlbumMetadata? {
        JSONFile.load(AlbumMetadata.self, from: metadataURL(albumID: albumID), corruptFiles: corruptFiles)
    }

    func saveAlbumMetadata(_ metadata: AlbumMetadata) throws {
        let data = try JSONEncoder().encode(metadata)
        try data.write(to: metadataURL(albumID: metadata.album.id), options: .atomic)
    }

    func deleteAlbumMetadata(albumID: String) {
        try? fileManager.removeItem(at: metadataURL(albumID: albumID))
    }

    /// IDs of every album with metadata on disk.
    func albumIDsWithMetadata() -> Set<String> {
        let urls = (try? fileManager.contentsOfDirectory(at: albumsDirectory, includingPropertiesForKeys: nil)) ?? []
        return Set(urls.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent })
    }

    // MARK: - Artwork

    nonisolated func artworkURL(albumID: String) -> URL {
        albumsDirectory.appendingPathComponent("\(albumID).jpg")
    }

    func hasArtwork(albumID: String) -> Bool {
        fileManager.fileExists(atPath: artworkURL(albumID: albumID).path)
    }

    func deleteArtwork(albumID: String) {
        try? fileManager.removeItem(at: artworkURL(albumID: albumID))
    }

    // MARK: - Storage usage

    /// Bytes used by audio, artwork and metadata, split by whether the album or
    /// song is pinned (downloaded) or merely cached. Runs off the main actor.
    /// The combined size of `urls` in bytes, measured off the main thread.
    /// Missing files count as zero.
    nonisolated static func totalSize(of urls: [URL]) async -> Int {
        await Task.detached(priority: .utility) {
            urls.reduce(0) { total, url in
                total + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }.value
    }

    nonisolated func storageUsage(pinnedAlbumIDs: Set<String>, pinnedSongIDs: Set<String>) async -> StorageUsage {
        let albumsDirectory = albumsDirectory
        let songsDirectory = songsDirectory
        return await Task.detached(priority: .userInitiated) {
            Self.measure(albumsDirectory: albumsDirectory, songsDirectory: songsDirectory,
                         pinnedAlbumIDs: pinnedAlbumIDs, pinnedSongIDs: pinnedSongIDs)
        }.value
    }

    nonisolated private static func measure(albumsDirectory: URL, songsDirectory: URL,
                                            pinnedAlbumIDs: Set<String>, pinnedSongIDs: Set<String>) -> StorageUsage {
        let fileManager = FileManager.default
        func files(_ directory: URL) -> [URL] {
            (try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        }
        func size(_ url: URL) -> Int {
            (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }

        var usage = StorageUsage()
        for url in files(songsDirectory) {
            let songID = url.lastPathComponent.components(separatedBy: ".").first ?? ""
            if pinnedSongIDs.contains(songID) {
                usage.downloadedBytes += size(url)
            } else {
                usage.cachedAudioBytes += size(url)
            }
        }
        for url in files(albumsDirectory) {
            let name = url.lastPathComponent
            if name.hasSuffix(".json") {
                if pinnedAlbumIDs.contains(String(name.dropLast(5))) {
                    usage.downloadedBytes += size(url)
                }
            } else if name.hasSuffix(".jpg") {
                if pinnedAlbumIDs.contains(String(name.dropLast(4))) {
                    usage.downloadedBytes += size(url)
                } else {
                    usage.artworkBytes += size(url)
                }
            }
        }
        return usage
    }

    /// Deletes artwork for albums that aren't pinned.
    func deleteArtwork(exceptAlbumIDs keep: Set<String>) {
        let urls = (try? fileManager.contentsOfDirectory(at: albumsDirectory, includingPropertiesForKeys: nil)) ?? []
        for url in urls where url.pathExtension == "jpg" {
            if !keep.contains(url.deletingPathExtension().lastPathComponent) {
                try? fileManager.removeItem(at: url)
            }
        }
    }
}

struct StorageUsage: Equatable, Sendable {
    /// Audio of songs that aren't part of a downloaded album.
    var cachedAudioBytes = 0
    /// Audio, metadata and artwork of downloaded albums.
    var downloadedBytes = 0
    /// Artwork of albums that aren't downloaded.
    var artworkBytes = 0
}
