import Foundation
import os

struct SongSearchEntry: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let artistName: String
    let albumName: String
    let albumID: String
    let duration: Double?

    init(id: String, name: String, artistName: String, albumName: String, albumID: String, duration: Double?) {
        self.id = id
        self.name = name
        self.artistName = artistName
        self.albumName = albumName
        self.albumID = albumID
        self.duration = duration
    }

    init(_ song: Song) {
        self.init(id: song.id, name: song.name, artistName: song.artistName, albumName: song.albumName,
                  albumID: song.albumID, duration: song.duration)
    }
}

/// Thread-safe for the Siri extension's synchronous reads; files are written atomically.
final class LibraryIndex: Sendable {
    private struct State: Sendable {
        var storageDirectory: URL?
        var albums: [Album] = []
        var songEntries: [SongSearchEntry] = []
        var metadata: [String: AlbumMetadata] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>
    private let corruptFiles: CorruptFileSignal?

    init(storageDirectory: URL? = SharedStorage.activeAccountRoot(), corruptFiles: CorruptFileSignal? = nil) {
        self.corruptFiles = corruptFiles
        state = OSAllocatedUnfairLock(initialState: State(storageDirectory: storageDirectory))
        load(from: storageDirectory)
    }


    struct PreparedStorage: Sendable {
        fileprivate let directory: URL?
        fileprivate let albums: [Album]
        fileprivate let songEntries: [SongSearchEntry]
        fileprivate let corruptURLs: [URL]
    }

    func prepareStorageDirectory(_ directory: URL?) async -> PreparedStorage {
        await Task.detached(priority: .userInitiated) {
            guard let directory else {
                return PreparedStorage(directory: nil, albums: [], songEntries: [], corruptURLs: [])
            }
            var corruptURLs: [URL] = []
            func load<Value: Decodable>(_ type: Value.Type, from url: URL) -> Value? {
                switch JSONFile.load(type, from: url) {
                case .missing:
                    return nil
                case .loaded(let value):
                    return value
                case .corrupt:
                    corruptURLs.append(url)
                    return nil
                }
            }
            let albums = load([Album].self, from: Self.albumsIndexURL(directory)) ?? []
            let entries = load([SongSearchEntry].self, from: Self.songsIndexURL(directory)) ?? []
            return PreparedStorage(directory: directory, albums: albums, songEntries: entries,
                                   corruptURLs: corruptURLs)
        }.value
    }

    func applyPreparedStorage(_ prepared: PreparedStorage) {
        state.withLock { state in
            state = State(storageDirectory: prepared.directory, albums: prepared.albums,
                          songEntries: prepared.songEntries)
        }
        for url in prepared.corruptURLs {
            JSONFile.quarantine(url)
            corruptFiles?.report()
        }
    }

    func setStorageDirectory(_ directory: URL?) {
        state.withLock { $0 = State(storageDirectory: directory) }
        load(from: directory)
    }

    func useStorageDirectory(_ directory: URL?) {
        guard directory != state.withLock({ $0.storageDirectory }) else { return }
        setStorageDirectory(directory)
    }

    private func load(from directory: URL?) {
        guard let directory else { return }
        let albums = JSONFile.load([Album].self, from: Self.albumsIndexURL(directory), corruptFiles: corruptFiles)
        let entries = JSONFile.load([SongSearchEntry].self, from: Self.songsIndexURL(directory), corruptFiles: corruptFiles)
        state.withLock { state in
            // Ignore the result if the location changed meanwhile.
            guard state.storageDirectory == directory else { return }
            state.albums = albums ?? []
            state.songEntries = entries ?? []
        }
    }


    var albums: [Album] {
        state.withLock { $0.albums }
    }

    func replaceAlbums(_ albums: [Album]) {
        let directory = state.withLock { state -> URL? in
            state.albums = albums
            return state.storageDirectory
        }
        save(albums, to: directory.map(Self.albumsIndexURL))
    }

    func updateAlbum(_ album: Album) {
        let (albums, directory) = state.withLock { state -> ([Album], URL?) in
            if let index = state.albums.firstIndex(where: { $0.id == album.id }) {
                state.albums[index] = album
            } else {
                state.albums.append(album)
            }
            return (state.albums, state.storageDirectory)
        }
        save(albums, to: directory.map(Self.albumsIndexURL))
    }


    var songEntries: [SongSearchEntry] {
        state.withLock { $0.songEntries }
    }

    func replaceSongEntries(_ entries: [SongSearchEntry]) {
        let directory = state.withLock { state -> URL? in
            state.songEntries = entries
            return state.storageDirectory
        }
        save(entries, to: directory.map(Self.songsIndexURL))
    }

    func updateSongEntries(forAlbumIDs albumIDs: Set<String>) {
        var entries = songEntries.filter { !albumIDs.contains($0.albumID) }
        for albumID in albumIDs {
            entries += songs(inAlbum: albumID).map(SongSearchEntry.init)
        }
        replaceSongEntries(entries)
    }

    func albumIDsWithSongs(matching query: String, excluding excluded: Set<String>) -> Set<String> {
        var result = Set<String>()
        for entry in songEntries where !excluded.contains(entry.albumID) && Self.matches(entry.name, query) {
            result.insert(entry.albumID)
        }
        return result
    }

    func songs(inAlbum albumID: String) -> [Song] {
        metadata(albumID: albumID)?.songs ?? []
    }

    func songs(inAlbums albums: [Album]) -> [Song] {
        albums.flatMap { songs(inAlbum: $0.id) }
    }

    func invalidateMetadata(albumID: String) {
        _ = state.withLock { $0.metadata.removeValue(forKey: albumID) }
    }

    func storedArtworkData(albumID: String) -> Data? {
        guard let directory = state.withLock({ $0.storageDirectory }) else { return nil }
        let url = Self.albumsDirectory(directory).appendingPathComponent("\(albumID).jpg")
        do {
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch {
            Log.library.error("Reading artwork for \(albumID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func metadata(albumID: String) -> AlbumMetadata? {
        let (cached, directory) = state.withLock { ($0.metadata[albumID], $0.storageDirectory) }
        if let cached { return cached }
        guard let directory else { return nil }
        let url = Self.albumsDirectory(directory).appendingPathComponent("\(albumID).json")
        guard let metadata = JSONFile.load(AlbumMetadata.self, from: url, corruptFiles: corruptFiles) else { return nil }
        state.withLock { state in
            if state.storageDirectory == directory {
                state.metadata[albumID] = metadata
            }
        }
        return metadata
    }


    private func save<Value: Encodable>(_ value: Value, to url: URL?) {
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(value).write(to: url, options: .atomic)
        } catch {
            Log.library.error("Saving \(url.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func albumsDirectory(_ root: URL) -> URL { root.appendingPathComponent("albums", isDirectory: true) }
    private static func albumsIndexURL(_ root: URL) -> URL { root.appendingPathComponent("albums.json") }
    private static func songsIndexURL(_ root: URL) -> URL { root.appendingPathComponent("songs.json") }


    static func matches(_ string: String, _ query: String) -> Bool {
        string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
