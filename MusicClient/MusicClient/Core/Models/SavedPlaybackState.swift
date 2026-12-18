import Foundation

/// The last song and position, persisted so playback can be restored after
/// relaunch and when CarPlay connects.
struct SavedPlaybackState: Codable, Equatable, Sendable {
    let albumID: String
    let songID: String
    let currentTime: TimeInterval
    /// Whether playback was playing (or meant to be) when saved.
    let wasPlaying: Bool?

    /// Stored names predate the Swift naming; saved state uses them.
    private enum CodingKeys: String, CodingKey {
        case currentTime, wasPlaying
        case albumID = "albumId"
        case songID = "songId"
    }
}
