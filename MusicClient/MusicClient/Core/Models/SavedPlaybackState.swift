import Foundation

struct SavedPlaybackState: Codable, Equatable, Sendable {
    let albumID: String
    let songID: String
    let currentTime: TimeInterval
    let wasPlaying: Bool?

    private enum CodingKeys: String, CodingKey {
        case currentTime, wasPlaying
        case albumID = "albumId"
        case songID = "songId"
    }
}
