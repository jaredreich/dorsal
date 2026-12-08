import Foundation
import Intents
import Combine

struct SongSearchEntry: Codable {
    let id: String
    let name: String
    let artistName: String
    let albumName: String
    let albumId: String
    let duration: Double?
}

protocol SearchManaging {
    func updateAlbumInIndex(_ album: Album)
    func replaceAlbumsIndex(_ albums: [Album])
    func getAllAlbumsFromMetadata() -> [Album]
    func replaceSongsIndex(_ entries: [SongSearchEntry])
    func getAlbumIdsMatchingSongs(query: String, excluding: Set<String>) -> Set<String>
    func updateSongsIndex(forAlbumIds albumIds: Set<String>)
    func getAllSongsIndex() -> [SongSearchEntry]
    func getAllSongsFromAlbums(_ albums: [Album]) -> [Song]
    func getSongsForAlbum(_ albumId: String) -> [Song]
    func invalidateAlbumMetadata(albumId: String)
    func notifyAlbumMetadataChanged(albumId: String)
    var albumMetadataPublisher: AnyPublisher<String, Never> { get }
    func searchAlbumsByName(albums: [Album], _ query: String) -> [Album]
    func searchAlbumsByArtist(albums: [Album], query: String) -> [Album]
    func searchSongsByTitle(albums: [Album], query: String) -> [Song]
    func resolveMediaItems(from mediaSearch: INMediaSearch) -> [INPlayMediaMediaItemResolutionResult]
}

class SearchManager: SearchManaging, ObservableObject {
    let objectWillChange = ObservableObjectPublisher()
    static let shared = SearchManager()

    private let fileManager = FileManager.default
    private let appGroupId = "group.com.jaredreich.shared"

    private var albumsCache: [Album] = []
    private var songsSearchCache: [SongSearchEntry] = []
    // Avoid re-reading and decoding the same album JSON during navigation and offline-state updates.
    private let albumMetadataCacheLock = NSLock()
    private var albumMetadataCache: [String: AlbumMetadata] = [:]
    private let albumMetadataChangedSubject = PassthroughSubject<String, Never>()
    var albumMetadataPublisher: AnyPublisher<String, Never> {
        albumMetadataChangedSubject.eraseToAnyPublisher()
    }

    private var storageDirectory: URL? {
        fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupId)?
            .appendingPathComponent("Storage", isDirectory: true)
    }

    private var albumsDirectory: URL? {
        storageDirectory?.appendingPathComponent("albums", isDirectory: true)
    }

    private var albumsIndexUrl: URL? {
        storageDirectory?.appendingPathComponent("albums.json")
    }

    private var songsIndexUrl: URL? {
        storageDirectory?.appendingPathComponent("songs.json")
    }

    private init() {
        loadAlbumsIndex()
        loadSongsIndex()
    }

    private func loadAlbumsIndex() {
        guard let url = albumsIndexUrl,
              fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let albums = try? JSONDecoder().decode([Album].self, from: data) else {
            return
        }
        albumsCache = albums
    }

    private func saveAlbumsIndex() {
        guard let url = albumsIndexUrl, let dir = storageDirectory else { return }
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(albumsCache) {
            try? data.write(to: url)
        }
    }

    func updateAlbumInIndex(_ album: Album) {
        if let index = albumsCache.firstIndex(where: { $0.id == album.id }) {
            albumsCache[index] = album
        } else {
            albumsCache.append(album)
        }
        saveAlbumsIndex()
    }

    func replaceAlbumsIndex(_ albums: [Album]) {
        albumsCache = albums
        saveAlbumsIndex()
    }

    func getAllAlbumsFromMetadata() -> [Album] {
        return albumsCache
    }

    private func loadSongsIndex() {
        guard let url = songsIndexUrl,
              fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let entries = try? JSONDecoder().decode([SongSearchEntry].self, from: data) else {
            return
        }
        songsSearchCache = entries
    }

    private func saveSongsIndex() {
        guard let url = songsIndexUrl, let dir = storageDirectory else { return }
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(songsSearchCache) {
            try? data.write(to: url)
        }
    }

    func replaceSongsIndex(_ entries: [SongSearchEntry]) {
        songsSearchCache = entries
        saveSongsIndex()
    }

    // Returns album IDs that have at least one song matching the query,
    // skipping albums already matched by name/artist (passed in as `excluding`).
    func getAlbumIdsMatchingSongs(query: String, excluding: Set<String>) -> Set<String> {
        var result = Set<String>()
        for entry in songsSearchCache {
            guard !excluding.contains(entry.albumId) else { continue }
            if fuzzyMatch(entry.name, query) {
                result.insert(entry.albumId)
            }
        }
        return result
    }

    func updateSongsIndex(forAlbumIds albumIds: Set<String>) {
        var entries = songsSearchCache.filter { !albumIds.contains($0.albumId) }
        for albumId in albumIds {
            let songs = getSongsForAlbum(albumId)
            entries.append(contentsOf: songs.map {
                SongSearchEntry(id: $0.id, name: $0.name, artistName: $0.artistName, albumName: $0.albumName, albumId: $0.albumId, duration: $0.duration)
            })
        }
        replaceSongsIndex(entries)
    }

    func getAllSongsIndex() -> [SongSearchEntry] {
        return songsSearchCache
    }

    func getAllSongsFromAlbums(_ albums: [Album]) -> [Song] {
        return albums.flatMap { getSongsForAlbum($0.id) }
    }

    func getSongsForAlbum(_ albumId: String) -> [Song] {
        return loadAlbumMetadata(albumId: albumId)?.songs ?? []
    }

    func invalidateAlbumMetadata(albumId: String) {
        albumMetadataCacheLock.lock()
        albumMetadataCache.removeValue(forKey: albumId)
        albumMetadataCacheLock.unlock()
    }

    func notifyAlbumMetadataChanged(albumId: String) {
        albumMetadataChangedSubject.send(albumId)
    }

    func searchAlbumsByName(albums: [Album], _ query: String) -> [Album] {
        return albums.filter { fuzzyMatch($0.name, query) }
    }

    func searchAlbumsByArtist(albums: [Album], query: String) -> [Album] {
        return albums.filter { fuzzyMatch($0.artistName, query) }
    }

    func searchSongsByTitle(albums: [Album], query: String) -> [Song] {
        return getAllSongsFromAlbums(albums).filter { fuzzyMatch($0.name, query) }
    }

    func resolveMediaItems(from mediaSearch: INMediaSearch) -> [INPlayMediaMediaItemResolutionResult] {
        let mediaType = mediaSearch.mediaType
        let mediaTypeIsOther = mediaType != .artist && mediaType != .album && mediaType != .song
        let mediaName = mediaSearch.mediaName ?? ""
        let artistName = mediaSearch.artistName ?? ""
        let albumName = mediaSearch.albumName ?? ""

        var mediaTypeString: String {
            switch mediaType {
            case .song: return "song"
            case .album: return "album"
            case .artist: return "artist"
            default: return "other"
            }
        }

        var artistSearchValue = ""
        if (!artistName.isEmpty) {
            artistSearchValue = artistName
        } else if (mediaType == .artist) {
            artistSearchValue = mediaName
        }

        var albumSearchValue = ""
        if (!albumName.isEmpty) {
            albumSearchValue = albumName
        } else if (mediaType == .album) {
            albumSearchValue = mediaName
        }

        var songSearchValue = ""
        if (mediaType == .song) {
            songSearchValue = mediaName
        } else if (
            mediaType == .album &&
            !albumName.isEmpty &&
            mediaName != albumName
        ) {
            songSearchValue = mediaName
        } else if (
            mediaTypeIsOther &&
            !artistName.isEmpty &&
            !albumName.isEmpty &&
            mediaName != artistName &&
            mediaName != albumName
        ) {
            songSearchValue = mediaName
        }

        var otherSearchValue = ""
        if (mediaTypeIsOther) {
            otherSearchValue = mediaName
        }

        var albums = self.getAllAlbumsFromMetadata()
        var songs = self.getAllSongsFromAlbums(albums)

        if (!artistSearchValue.isEmpty) {
            songs = songs.filter { song in
                fuzzyMatch(song.artistName, artistSearchValue)
            }
            albums = albums.filter { album in
                fuzzyMatch(album.artistName, artistSearchValue)
            }
        }
        if (!albumSearchValue.isEmpty) {
            songs = songs.filter { song in
                fuzzyMatch(song.albumName, albumSearchValue)
            }
            albums = albums.filter { album in
                fuzzyMatch(album.name, albumSearchValue)
            }
        }
        if (!songSearchValue.isEmpty) {
            songs = songs.filter { song in
                fuzzyMatch(song.name, songSearchValue)
            }
        }

        songs = songs.sorted { $0.name < $1.name }
        albums = albums.sorted { $0.name < $1.name }

        var albumToPlay: Album? = nil
        var songToPlay: Song? = nil

        if (!songSearchValue.isEmpty) {
            // Specific song
            if (!songs.isEmpty) {
                songToPlay = songs.first
            }
        } else if (
            !albumSearchValue.isEmpty &&
            songSearchValue.isEmpty
        ) {
            // Specific album, no specific song
            albumToPlay = albums.first
        } else if (
            !artistSearchValue.isEmpty &&
            albumSearchValue.isEmpty &&
            songSearchValue.isEmpty &&
            otherSearchValue.isEmpty
        ) {
            if (mediaType == .song) {
                // User requested specific artist, "any song"
                songToPlay = songs.randomElement()
            } else {
                // User requested specific artist, "any album" or no other specifics
                albumToPlay = albums.randomElement()
            }
        } else if (!otherSearchValue.isEmpty) {
            // If we got here, then we can search our content but it's not specific.
            // Search everything and prioritize in the order "artist -> album -> song"
            // Artists can have self-titled albums and we shall prefer playing the artist over the song (choosing random album from artist to play)
            // Albums can have self-titled songs and we shall prefer playing the album over the song

            let songsMatch = self.searchSongsByTitle(albums: albums, query: otherSearchValue)
            let albumsMatch = self.searchAlbumsByName(albums: albums, otherSearchValue)
            let albumsMatchByArtist = self.searchAlbumsByArtist(albums: albums, query: otherSearchValue)

            if (!albumsMatchByArtist.isEmpty) {
                // Artist found and prioritized accordingly
                albumToPlay = albumsMatchByArtist.randomElement()
            } else if (!albumsMatch.isEmpty) {
                // Album found and prioritized accordingly
                albumToPlay = albumsMatch.first
            } else if (!songsMatch.isEmpty) {
                // Song found and prioritized accordingly
                songToPlay = songsMatch.first
            }
        } else if (
            artistSearchValue.isEmpty &&
            albumSearchValue.isEmpty &&
            songSearchValue.isEmpty &&
            otherSearchValue.isEmpty
        ) {
            if (mediaType == .song) {
                // User requested "any song"
                songToPlay = songs.randomElement()
            } else {
                // User requested "any music" or "any album" or "any artist"
                albumToPlay = albums.randomElement()
            }
        }

        var items: [INMediaItem] = []

        if let albumToPlay = albumToPlay {
            items = [
                makeMediaItem(
                    type: .album,
                    id: albumToPlay.id,
                    name: albumToPlay.name,
                    artist: albumToPlay.artistName,
                    artworkUrl: albumToPlay.imageUrl
                )
            ]
            return [INPlayMediaMediaItemResolutionResult.success(with: items[0])]
        }

        if let songToPlay = songToPlay {
            items = [
                makeMediaItem(
                    type: .song,
                    id: songToPlay.id,
                    name: songToPlay.name,
                    artist: songToPlay.artistName,
                    artworkUrl: songToPlay.imageUrl
                )
            ]
            return [INPlayMediaMediaItemResolutionResult.success(with: items[0])]
        }

        // If we got here, nothing to play
        return [INPlayMediaMediaItemResolutionResult.unsupported()]
    }

    private func makeMediaItem(
        type: INMediaItemType,
        id: String,
        name: String,
        artist: String,
        artworkUrl: String?
    ) -> INMediaItem {
        let artwork: INImage? = {
            guard let urlString = artworkUrl, let url = URL(string: urlString) else {
                return nil
            }
            return INImage(url: url)
        }()

        return INMediaItem(
            identifier: id,
            title: name,
            type: type,
            artwork: artwork,
            artist: artist
        )
    }

    private func loadAlbumMetadata(albumId: String) -> AlbumMetadata? {
        albumMetadataCacheLock.lock()
        let cached = albumMetadataCache[albumId]
        albumMetadataCacheLock.unlock()
        if let cached {
            return cached
        }

        guard let albumsDir = albumsDirectory else { return nil }
        let url = albumsDir.appendingPathComponent("\(albumId).json")
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let metadata = try? JSONDecoder().decode(AlbumMetadata.self, from: data) else {
            return nil
        }

        albumMetadataCacheLock.lock()
        albumMetadataCache[albumId] = metadata
        albumMetadataCacheLock.unlock()
        return metadata
    }

    private func fuzzyMatch(_ string: String, _ query: String) -> Bool {
        return string.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
