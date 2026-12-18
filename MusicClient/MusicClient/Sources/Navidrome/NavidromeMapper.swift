import Foundation

/// Maps Subsonic DTOs into app models.
enum NavidromeMapper {
    /// Albums need an ID and a name.
    static func album(from dto: SubsonicAlbum) -> Album? {
        guard let id = dto.id, let name = dto.name else { return nil }
        return Album(
            id: id,
            name: name,
            artistName: dto.artist ?? "",
            year: dto.year.flatMap { $0 > 0 ? $0 : nil },
            songCount: dto.songCount,
            dateAdded: dto.created.flatMap(parseDate),
            // The exact coverArt value: it addresses the image and changes when
            // the image changes.
            artworkRevision: dto.coverArt
        )
    }

    /// Songs need an ID, a title and an album ID. `albumID` fills in when the
    /// listing is for one album.
    static func song(from dto: SubsonicSong, albumID fallbackAlbumID: String? = nil, albumName fallbackAlbumName: String? = nil) -> Song? {
        guard let id = dto.id, let title = dto.title, let albumID = dto.albumID ?? fallbackAlbumID else { return nil }
        return Song(
            id: id,
            name: title,
            artistName: dto.artist ?? "",
            albumName: dto.album ?? fallbackAlbumName ?? "",
            albumID: albumID,
            duration: dto.duration.map(TimeInterval.init),
            trackNumber: dto.track,
            discNumber: dto.discNumber,
            mediaTag: mediaRevision(dto)
        )
    }

    /// Subsonic has no per-file revision, so the file's properties stand in for
    /// one: a replaced file almost always differs in at least one of them. (A
    /// replacement identical in every property isn't detected.)
    static func mediaRevision(_ dto: SubsonicSong) -> String? {
        let parts: [String?] = [
            dto.size.map(String.init), dto.suffix, dto.duration.map(String.init), dto.bitRate.map(String.init),
            dto.bitDepth.map(String.init), dto.samplingRate.map(String.init), dto.channelCount.map(String.init),
        ]
        guard parts.contains(where: { $0 != nil }) else { return nil }
        return parts.map { $0 ?? "" }.joined(separator: "|")
    }

    /// Subsonic dates are ISO 8601, with or without fractional seconds.
    static func parseDate(_ string: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: string) { return date }
        return ISO8601DateFormatter().date(from: string)
    }
}
