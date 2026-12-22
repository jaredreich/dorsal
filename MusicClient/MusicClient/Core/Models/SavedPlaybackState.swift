import Foundation

struct SavedPlaybackState: Codable, Equatable, Sendable {
    let albumID: String
    let songID: String
    let currentTime: TimeInterval
}
