enum AlbumCacheState: Equatable, Sendable {
    case notCached
    case partial
    case full
}

struct OfflineAvailability: Equatable, Sendable {
    var albums: [Album] = []
    var albumCacheStates: [String: AlbumCacheState] = [:]

    static func compute(
        albums: [Album],
        pinned: Set<String>,
        cachedSongIDs: Set<String>,
        songsForAlbum: (String) -> [Song]
    ) -> OfflineAvailability {
        var result = OfflineAvailability()
        for album in albums {
            let songs = songsForAlbum(album.id)
            let cachedSongCount = songs.lazy.filter { cachedSongIDs.contains($0.id) }.count
            let cacheState: AlbumCacheState
            if cachedSongCount == 0 {
                cacheState = .notCached
            } else if cachedSongCount == songs.count {
                cacheState = .full
            } else {
                cacheState = .partial
            }
            result.albumCacheStates[album.id] = cacheState
            if pinned.contains(album.id) || cacheState != .notCached {
                result.albums.append(album)
            }
        }
        return result
    }
}
