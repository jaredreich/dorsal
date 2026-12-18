import Foundation

struct Song: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let artistName: String
    let albumName: String
    let albumID: String
    let duration: TimeInterval?
    let trackNumber: Int?
    let discNumber: Int?
    /// Opaque, source-provided revision of the audio file. A change means a
    /// cached copy is stale.
    let mediaTag: String?

    /// Stored names predate the Swift naming; saved libraries use them.
    private enum CodingKeys: String, CodingKey {
        case id, name, artistName, albumName, duration, trackNumber, discNumber, mediaTag
        case albumID = "albumId"
    }
}

extension Array where Element == Song {
    var totalDuration: TimeInterval {
        compactMap { $0.duration }.reduce(0, +)
    }

    var totalMinutes: Int {
        Int(totalDuration / 60)
    }

    func sortedByTrack() -> [Song] {
        self.sorted { song1, song2 in
            let disc1 = song1.discNumber ?? 1
            let disc2 = song2.discNumber ?? 1
            if disc1 != disc2 {
                return disc1 < disc2
            }
            return (song1.trackNumber ?? 0) < (song2.trackNumber ?? 0)
        }
    }
}
