import Foundation

enum JellyfinMapper {
    static func album(from item: JellyfinItem) -> Album? {
        guard let id = item.id,
              let name = item.name,
              let albumArtist = item.albumArtist else {
            return nil
        }

        return Album(
            id: id,
            name: name,
            artistName: albumArtist,
            year: item.productionYear,
            songCount: item.childCount,
            dateAdded: item.dateCreated.flatMap(parseDate),
            artworkRevision: item.imageTags?["Primary"]
        )
    }

    static func librarySong(from item: JellyfinItem) -> Song? {
        guard let id = item.id,
              let title = item.name,
              let albumName = item.album,
              let albumID = item.albumID else {
            return nil
        }

        return Song(
            id: id,
            name: title,
            artistName: item.albumArtist ?? item.artists?.first ?? "",
            albumName: albumName,
            albumID: albumID,
            duration: item.runTimeTicks.map(duration(fromTicks:)),
            trackNumber: item.indexNumber,
            discNumber: item.parentIndexNumber,
            mediaTag: item.mediaSources?.first?.eTag
        )
    }

    static func albumSong(from item: JellyfinItem, albumID: String) -> Song? {
        guard let id = item.id,
              let name = item.name,
              let albumName = item.album else {
            return nil
        }

        return Song(
            id: id,
            name: name,
            artistName: item.artists?.first ?? "",
            albumName: albumName,
            albumID: albumID,
            duration: item.runTimeTicks.map(duration(fromTicks:)),
            trackNumber: item.indexNumber,
            discNumber: item.parentIndexNumber,
            mediaTag: item.mediaSources?.first?.eTag
        )
    }

    /// Jellyfin durations are in 100-nanosecond ticks.
    static func duration(fromTicks ticks: Int64) -> TimeInterval {
        TimeInterval(ticks) / 10_000_000
    }

    static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string)
    }
}
