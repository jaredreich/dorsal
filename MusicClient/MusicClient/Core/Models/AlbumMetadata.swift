import Foundation

struct AlbumMetadata: Codable, Sendable {
    let album: Album
    let songs: [Song]
}
