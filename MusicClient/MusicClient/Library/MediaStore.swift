import Foundation
import Observation
import os

private struct CachedFileSnapshot: Sendable {
    let songID: String
    let url: URL
    let exists: Bool
    let fileSize: Int?
    let modificationDate: Date?

    init(songID: String, url: URL, fileManager: FileManager = .default) {
        self.songID = songID
        self.url = url
        exists = fileManager.fileExists(atPath: url.path)
        var size: Int?
        var modified: Date?
        if exists, let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
            size = values.fileSize
            modified = values.contentModificationDate
        }
        fileSize = size
        modificationDate = modified
    }
}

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

    private(set) var cachedContentVersion = 0

    @ObservationIgnored let cachedContentChanges = ChangeBroadcaster<Void>()

    private var cachedFiles: [String: URL] = [:]
    @ObservationIgnored private let fileManager = FileManager.default

    @ObservationIgnored private let corruptFiles: CorruptFileSignal?

    init(rootDirectory: URL, corruptFiles: CorruptFileSignal? = nil) {
        self.corruptFiles = corruptFiles
        paths = OSAllocatedUnfairLock(initialState: Paths(root: rootDirectory))
        prepareDirectories()
        cachedFiles = Self.scanSongs(in: songsDirectory)
    }

    struct PreparedRoot: Sendable {
        fileprivate let rootDirectory: URL
        fileprivate let cachedFiles: [String: URL]
    }

    nonisolated static func prepareRoot(_ rootDirectory: URL) async -> PreparedRoot {
        await Task.detached(priority: .userInitiated) {
            let paths = Paths(root: rootDirectory)
            createDirectories([rootDirectory, paths.albums, paths.songs])
            return PreparedRoot(rootDirectory: rootDirectory, cachedFiles: scanSongs(in: paths.songs))
        }.value
    }

    func applyPreparedRoot(_ prepared: PreparedRoot) {
        guard prepared.rootDirectory != rootDirectory else { return }
        paths.withLock { $0 = Paths(root: prepared.rootDirectory) }
        cachedFiles = prepared.cachedFiles
        noteCachedContentChanged()
    }

    private func prepareDirectories() {
        Self.createDirectories([rootDirectory, albumsDirectory, songsDirectory])
    }

    nonisolated private static func createDirectories(_ directories: [URL]) {
        let fileManager = FileManager.default
        for directory in directories {
            do {
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                Log.library.error("Creating \(directory.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    nonisolated private static func removeFile(at url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
        } catch {
            Log.library.error("Removing \(url.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    nonisolated private static func directoryContents(at directory: URL, includingPropertiesForKeys keys: [URLResourceKey] = []) -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys.isEmpty ? nil : keys)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return []
        } catch {
            Log.library.error("Listing \(directory.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }


    var cachedSongIDs: Set<String> { Set(cachedFiles.keys) }

    func isCached(songID: String) -> Bool {
        cachedFiles[songID] != nil
    }

    func cachedFileURL(for songID: String) -> URL? {
        cachedFiles[songID]
    }

    func registerCachedFile(_ url: URL, songID: String) {
        cachedFiles[songID] = url
        noteCachedContentChanged()
    }

    @discardableResult
    func removeCachedSongs(_ songIDs: some Sequence<String>) -> Set<String> {
        var removed = Set<String>()
        for songID in songIDs {
            guard let url = cachedFiles[songID] else { continue }
            do {
                try fileManager.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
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

    func removeCachedSongsOffMain(_ songIDs: some Sequence<String>, rootDirectory expectedRoot: URL? = nil) async -> Set<String> {
        let root = expectedRoot ?? rootDirectory
        guard rootDirectory.standardizedFileURL == root.standardizedFileURL else { return [] }
        let fileManager = FileManager.default
        let snapshots = songIDs.compactMap { songID -> CachedFileSnapshot? in
            cachedFiles[songID].map { CachedFileSnapshot(songID: songID, url: $0, fileManager: fileManager) }
        }
        guard !snapshots.isEmpty else { return [] }
        await Task.detached(priority: .utility) {
            let fileManager = FileManager.default
            for snapshot in snapshots {
                let url = snapshot.url
                if snapshot.exists {
                    let current = CachedFileSnapshot(songID: snapshot.songID, url: url, fileManager: fileManager)
                    guard current.exists,
                          current.fileSize == snapshot.fileSize,
                          current.modificationDate == snapshot.modificationDate else { continue }
                } else if fileManager.fileExists(atPath: url.path) {
                    continue
                }
                do {
                    try fileManager.removeItem(at: url)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                } catch {
                    Log.downloads.error("Failed to delete cached song \(snapshot.songID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            }
        }.value
        guard rootDirectory.standardizedFileURL == root.standardizedFileURL else { return [] }
        var removed = Set<String>()
        for snapshot in snapshots where cachedFiles[snapshot.songID] == snapshot.url {
            guard !fileManager.fileExists(atPath: snapshot.url.path) else { continue }
            cachedFiles[snapshot.songID] = nil
            removed.insert(snapshot.songID)
        }
        if !removed.isEmpty {
            noteCachedContentChanged()
        }
        return removed
    }

    nonisolated func destinationURL(songID: String, fileExtension: String) -> URL {
        songsDirectory.appendingPathComponent("\(songID).\(fileExtension)")
    }

    private func noteCachedContentChanged() {
        cachedContentVersion += 1
        cachedContentChanges.send(())
    }

    private nonisolated static func scanSongs(in directory: URL) -> [String: URL] {
        let urls = directoryContents(at: directory)
        var files: [String: URL] = [:]
        for url in urls {
            files[url.deletingPathExtension().lastPathComponent] = url
        }
        return files
    }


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
        Self.removeFile(at: metadataURL(albumID: albumID))
    }

    func albumIDsWithMetadata() -> Set<String> {
        let urls = Self.directoryContents(at: albumsDirectory)
        return Set(urls.filter { $0.pathExtension == "json" }.map { $0.deletingPathExtension().lastPathComponent })
    }


    nonisolated func artworkURL(albumID: String) -> URL {
        albumsDirectory.appendingPathComponent("\(albumID).jpg")
    }

    func hasArtwork(albumID: String) -> Bool {
        fileManager.fileExists(atPath: artworkURL(albumID: albumID).path)
    }

    func deleteArtwork(albumID: String) {
        Self.removeFile(at: artworkURL(albumID: albumID))
    }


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
        func files(_ directory: URL) -> [URL] {
            Self.directoryContents(at: directory, includingPropertiesForKeys: [.fileSizeKey])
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

    func deleteArtwork(exceptAlbumIDs keep: Set<String>) {
        let urls = Self.directoryContents(at: albumsDirectory)
        for url in urls where url.pathExtension == "jpg" {
            if !keep.contains(url.deletingPathExtension().lastPathComponent) {
                Self.removeFile(at: url)
            }
        }
    }

    func deleteArtworkOffMain(exceptAlbumIDs keep: Set<String>, rootDirectory expectedRoot: URL? = nil) async {
        let root = (expectedRoot ?? rootDirectory).standardizedFileURL
        let directory = root.appendingPathComponent("albums", isDirectory: true)
        // Leave artwork saved after the clear began for newly started loads.
        let cutoff = Date()
        await Task.detached(priority: .utility) {
            let urls = Self.directoryContents(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
            for url in urls where url.pathExtension == "jpg" {
                guard !keep.contains(url.deletingPathExtension().lastPathComponent) else { continue }
                let modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                if let modified, modified > cutoff {
                    continue
                }
                Self.removeFile(at: url)
            }
        }.value
    }
}

struct StorageUsage: Equatable, Sendable {
    var cachedAudioBytes = 0
    var downloadedBytes = 0
    var artworkBytes = 0
}
