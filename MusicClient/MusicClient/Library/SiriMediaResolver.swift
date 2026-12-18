import Foundation
import Intents

/// Chooses what to play for a Siri request ("play <album>", "play <song> by
/// <artist>", "play some music") from the local library index. Used by the
/// Siri extension and by the app when iOS routes the request there.
struct SiriMediaResolver: Sendable {
    let index: LibraryIndex

    /// What a request resolved to.
    enum Choice: Equatable, Sendable {
        case album(Album)
        case song(Song)
    }

    func resolve(_ mediaSearch: INMediaSearch) -> [INPlayMediaMediaItemResolutionResult] {
        switch choose(mediaSearch) {
        case .album(let album):
            return [.success(with: mediaItem(type: .album, id: album.id, name: album.name,
                                             artist: album.artistName, albumID: album.id))]
        case .song(let song):
            return [.success(with: mediaItem(type: .song, id: song.id, name: song.name,
                                             artist: song.artistName, albumID: song.albumID))]
        case nil:
            return [.unsupported()]
        }
    }

    /// The album or song to play, or nil when nothing matches.
    func choose(_ mediaSearch: INMediaSearch) -> Choice? {
        let mediaType = mediaSearch.mediaType
        let mediaTypeIsOther = mediaType != .artist && mediaType != .album && mediaType != .song
        let mediaName = mediaSearch.mediaName ?? ""
        let artistName = mediaSearch.artistName ?? ""
        let albumName = mediaSearch.albumName ?? ""

        var artistQuery = ""
        if !artistName.isEmpty {
            artistQuery = artistName
        } else if mediaType == .artist {
            artistQuery = mediaName
        }

        var albumQuery = ""
        if !albumName.isEmpty {
            albumQuery = albumName
        } else if mediaType == .album {
            albumQuery = mediaName
        }

        var songQuery = ""
        if mediaType == .song {
            songQuery = mediaName
        } else if mediaType == .album && !albumName.isEmpty && mediaName != albumName {
            songQuery = mediaName
        } else if mediaTypeIsOther && !artistName.isEmpty && !albumName.isEmpty
                    && mediaName != artistName && mediaName != albumName {
            songQuery = mediaName
        }

        let otherQuery = mediaTypeIsOther ? mediaName : ""

        var albums = index.albums
        var songs = index.songs(inAlbums: albums)

        if !artistQuery.isEmpty {
            songs = songs.filter { LibraryIndex.matches($0.artistName, artistQuery) }
            albums = albums.filter { LibraryIndex.matches($0.artistName, artistQuery) }
        }
        if !albumQuery.isEmpty {
            songs = songs.filter { LibraryIndex.matches($0.albumName, albumQuery) }
            albums = albums.filter { LibraryIndex.matches($0.name, albumQuery) }
        }
        if !songQuery.isEmpty {
            songs = songs.filter { LibraryIndex.matches($0.name, songQuery) }
        }

        songs.sort { $0.name < $1.name }
        albums.sort { $0.name < $1.name }

        var albumToPlay: Album?
        var songToPlay: Song?

        if !songQuery.isEmpty {
            // A specific song.
            songToPlay = songs.first
        } else if !albumQuery.isEmpty {
            // A specific album, no specific song.
            albumToPlay = albums.first
        } else if !artistQuery.isEmpty && otherQuery.isEmpty {
            if mediaType == .song {
                // An artist, "any song".
                songToPlay = songs.randomElement()
            } else {
                // An artist, "any album" or nothing more specific.
                albumToPlay = albums.randomElement()
            }
        } else if !otherQuery.isEmpty {
            // Searchable but not specific: search everything, preferring
            // artist, then album, then song. Artists can have self-titled
            // albums (play a random album by the artist); albums can have
            // self-titled songs (play the album).
            let songsMatch = index.songs(inAlbums: albums).filter { LibraryIndex.matches($0.name, otherQuery) }
            let albumsMatch = albums.filter { LibraryIndex.matches($0.name, otherQuery) }
            let albumsMatchByArtist = albums.filter { LibraryIndex.matches($0.artistName, otherQuery) }

            if !albumsMatchByArtist.isEmpty {
                albumToPlay = albumsMatchByArtist.randomElement()
            } else if !albumsMatch.isEmpty {
                albumToPlay = albumsMatch.first
            } else if !songsMatch.isEmpty {
                songToPlay = songsMatch.first
            }
        } else {
            // Nothing specific at all.
            if mediaType == .song {
                // "Any song".
                songToPlay = songs.randomElement()
            } else {
                // "Any music", "any album" or "any artist".
                albumToPlay = albums.randomElement()
            }
        }

        if let albumToPlay { return .album(albumToPlay) }
        if let songToPlay { return .song(songToPlay) }
        return nil
    }

    private func mediaItem(type: INMediaItemType, id: String, name: String, artist: String, albumID: String) -> INMediaItem {
        // Artwork the app has stored for the album (shared app group), if any.
        let artwork = index.storedArtworkData(albumID: albumID).map { INImage(imageData: $0) }
        return INMediaItem(identifier: id, title: name, type: type, artwork: artwork, artist: artist)
    }
}
