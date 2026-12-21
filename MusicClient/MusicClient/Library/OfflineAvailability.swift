struct OfflineAvailability: Equatable, Sendable {
    var albums: [Album] = []
    var albumsWithCachedSongs: Set<String> = []

    static func compute(
        albums: [Album],
        pinned: Set<String>,
        cachedSongIDs: Set<String>,
        songsForAlbum: (String) -> [Song]
    ) -> OfflineAvailability {
        var result = OfflineAvailability()
        for album in albums {
            if pinned.contains(album.id) {
                result.albums.append(album)
                continue
            }
            if songsForAlbum(album.id).contains(where: { cachedSongIDs.contains($0.id) }) {
                result.albums.append(album)
                result.albumsWithCachedSongs.insert(album.id)
            }
        }
        return result
    }
}
