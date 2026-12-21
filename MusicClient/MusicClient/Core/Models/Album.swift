import Foundation

struct Album: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let artistName: String
    let year: Int?
    let songCount: Int?
    let dateAdded: Date?
    let artworkRevision: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, artistName, year, songCount, dateAdded
        case artworkRevision = "imageTag"
    }

    init(id: String, name: String, artistName: String, year: Int? = nil, songCount: Int? = nil, dateAdded: Date? = nil, artworkRevision: String? = nil) {
        self.id = id
        self.name = name
        self.artistName = artistName
        self.year = year
        self.songCount = songCount
        self.dateAdded = dateAdded
        self.artworkRevision = artworkRevision
    }

    static let legacyUnknownArtistName = "Unknown Artist"

    static func isUnknownArtist(_ name: String) -> Bool {
        name.isEmpty || name == legacyUnknownArtistName
    }

    static func standardSort(album1: Album, album2: Album) -> Bool {
        let unknown1 = isUnknownArtist(album1.artistName)
        let unknown2 = isUnknownArtist(album2.artistName)
        if unknown1 != unknown2 {
            return unknown2
        }
        let artistComparison = unknown1 ? ComparisonResult.orderedSame : album1.artistName.localizedStandardCompare(album2.artistName)
        if artistComparison != .orderedSame {
            return artistComparison == .orderedAscending
        }
        let year1 = album1.year ?? Int.max
        let year2 = album2.year ?? Int.max
        return year1 < year2
    }

    func hasMultipleDiscs(songs: [Song]) -> Bool {
        let discNumbers = Set(songs.compactMap { $0.discNumber })
        return discNumbers.count > 1
    }

    func groupedByDisc(songs: [Song]) -> [Int: [Song]] {
        Dictionary(grouping: songs) { $0.discNumber ?? 1 }
    }

    func sortedDiscNumbers(songs: [Song]) -> [Int] {
        Set(songs.compactMap { $0.discNumber ?? 1 }).sorted()
    }
}
