import Foundation
import os

/// One song in the search index (`songs.json`).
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

    /// Stored names predate the Swift naming; saved indexes use them.
    private enum CodingKeys: String, CodingKey {
        case id, name, artistName, albumName, duration
        case albumID = "albumId"
    }
}

/// The active account's library index: the album list (`albums.json`), the
/// song search index (`songs.json`) and each album's song list
/// (`albums/<id>.json`, cached after the first read).
///
/// Shared by the app and the Siri extension, which reads it from Siri's
/// background callbacks, so it's synchronous and thread-safe: all state is
/// behind one lock, and files are written atomically for the other process.
final class LibraryIndex: Sendable {
    private struct State: Sendable {
        /// The active account's MediaStore root; nil when there's none.
        var storageDirectory: URL?
        var albums: [Album] = []
        var songEntries: [SongSearchEntry] = []
        /// Decoded album files, so navigation doesn't re-read them.
        var metadata: [String: AlbumMetadata] = [:]
    }

    private let state: OSAllocatedUnfairLock<State>
    /// Where damaged files are reported; nil in read-only readers (the Siri
    /// extension), which leave such files for the app to deal with.
    private let corruptFiles: CorruptFileSignal?

    /// - Parameter storageDirectory: The active account's MediaStore root.
    ///   Defaults to the one the app recorded in the shared app group, which
    ///   is how the Siri extension finds the library.
    /// - Parameter corruptFiles: Receives reports of damaged files, which are
    ///   then moved aside. Pass nil to leave damaged files untouched.
    init(storageDirectory: URL? = SharedStorage.activeAccountRoot(), corruptFiles: CorruptFileSignal? = nil) {
        self.corruptFiles = corruptFiles
        state = OSAllocatedUnfairLock(initialState: State(storageDirectory: storageDirectory))
        load(from: storageDirectory)
    }

    // MARK: - Location

    /// Disk work needed before the index can switch to `directory`.
    /// Prepared off the main actor so decoding a large library doesn't stall
    /// the account transition. Damaged files are reported when the prepared
    /// state is applied.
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

    /// Installs a prepared account index, replacing the previous account's
    /// state and reporting any damaged files after the switch has committed.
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

    /// Switches to another account's library and reloads the index.
    func setStorageDirectory(_ directory: URL?) {
        state.withLock { $0 = State(storageDirectory: directory) }
        load(from: directory)
    }

    /// Switches only if `directory` isn't already the current one.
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

    // MARK: - Albums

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

    /// Adds `album`, or replaces the album with its ID.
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

    // MARK: - Songs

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

    /// Rebuilds the entries of `albumIDs` from their album files.
    func updateSongEntries(forAlbumIDs albumIDs: Set<String>) {
        var entries = songEntries.filter { !albumIDs.contains($0.albumID) }
        for albumID in albumIDs {
            entries += songs(inAlbum: albumID).map(SongSearchEntry.init)
        }
        replaceSongEntries(entries)
    }

    /// IDs of albums with a song whose title matches `query`, skipping
    /// `excluded` (albums already matched another way).
    func albumIDsWithSongs(matching query: String, excluding excluded: Set<String>) -> Set<String> {
        var result = Set<String>()
        for entry in songEntries where !excluded.contains(entry.albumID) && Self.matches(entry.name, query) {
            result.insert(entry.albumID)
        }
        return result
    }

    /// The album's songs from its album file, in stored order.
    func songs(inAlbum albumID: String) -> [Song] {
        metadata(albumID: albumID)?.songs ?? []
    }

    func songs(inAlbums albums: [Album]) -> [Song] {
        albums.flatMap { songs(inAlbum: $0.id) }
    }

    /// Forgets the cached album file (it was rewritten or deleted).
    func invalidateMetadata(albumID: String) {
        _ = state.withLock { $0.metadata.removeValue(forKey: albumID) }
    }

    /// The album's stored artwork, if the app has saved it.
    func storedArtworkData(albumID: String) -> Data? {
        guard let directory = state.withLock({ $0.storageDirectory }) else { return nil }
        return try? Data(contentsOf: Self.albumsDirectory(directory).appendingPathComponent("\(albumID).jpg"))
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

    // MARK: - Files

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

    // MARK: - Matching

    /// Case- and diacritic-insensitive substring match, used everywhere the
    /// library is searched.
    static func matches(_ string: String, _ query: String) -> Bool {
        string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
