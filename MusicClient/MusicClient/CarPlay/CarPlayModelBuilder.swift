import Foundation

/// Builds CarPlay list models from library and playback state. Pure, so every
/// rule about what CarPlay shows is testable.
enum CarPlayModelBuilder {
    struct Strings {
        var title: (FilterOption) -> String = { $0.localizedString }
        var randomAlbum = String(localized: "library.random_album")
        var play = String(localized: "album.play")
        var albumSummary: (_ year: Int?, _ songs: [Song]) -> String = LibraryFormat.albumSummary
        var disc: (Int) -> String = LibraryFormat.disc
        var signedOutTitle = String(localized: "carplay.unauthenticated.title")
        var signedOutMessage = String(localized: "carplay.unauthenticated.message")
        var appName = String(localized: "general.app_name")
    }

    // MARK: - Tabs

    /// A library tab. Library and Offline group albums by artist initial; if
    /// that won't fit CarPlay's limits, they show an A–Z index instead, each
    /// letter opening its albums.
    static func tab(_ filter: FilterOption, albums: [Album], playing: CarPlayPlaying,
                    limits: CarPlayLimits, strings: Strings = Strings()) -> CarPlayListModel {
        let title = strings.title(filter)
        switch filter {
        case .library, .offline:
            var sections: [CarPlaySection] = []
            if filter == .library, !albums.isEmpty {
                sections.append(CarPlaySection(rows: [randomAlbumRow(strings)]))
            }
            let groups = groupedByInitial(albums)
            let fits = sections.count + groups.count <= limits.maximumSectionCount
                && sections.reduce(0, { $0 + $1.rows.count }) + albums.count <= limits.maximumItemCount
            if fits {
                sections += groups.map { letter, albums in
                    CarPlaySection(header: letter, indexTitle: letter,
                                   rows: albums.map { albumRow($0, playing: playing) })
                }
            } else {
                let rows = groups.map { letter, _ in
                    CarPlayRow(id: "letter:\(letter)", kind: .letter(letter, filter: filter), title: letter, accessory: .disclosure)
                }
                sections.append(CarPlaySection(rows: Array(rows.prefix(limits.maximumItemCount - sections.count))))
            }
            return CarPlayListModel(title: title, sections: sections)

        case .latestAdded, .recentlyPlayed:
            let rows = albums.prefix(limits.maximumItemCount).map { albumRow($0, playing: playing) }
            return CarPlayListModel(title: title, sections: [CarPlaySection(rows: Array(rows))])
        }
    }

    /// Albums whose artist starts with `letter` (from the A–Z index).
    static func letterList(_ letter: String, albums: [Album], playing: CarPlayPlaying,
                           limits: CarPlayLimits) -> CarPlayListModel {
        let matching = albums.filter { initial(of: $0) == letter }
        let rows = matching.prefix(limits.maximumItemCount).map { albumRow($0, playing: playing) }
        return CarPlayListModel(title: letter, sections: [CarPlaySection(rows: Array(rows))])
    }

    static func signedOut(strings: Strings = Strings()) -> CarPlayListModel {
        CarPlayListModel(title: strings.appName, sections: [
            CarPlaySection(rows: [
                CarPlayRow(id: "signed-out", kind: .message, title: strings.signedOutTitle, detail: strings.signedOutMessage),
            ]),
        ])
    }

    // MARK: - Album detail

    /// An album: a Play row, then its songs (one section per disc when there's
    /// more than one).
    static func albumDetail(_ album: Album, songs: [Song], playing: CarPlayPlaying, isCached: (String) -> Bool,
                            pendingSongID: String?, limits: CarPlayLimits, strings: Strings = Strings()) -> CarPlayListModel {

        let playRow = CarPlayRow(
            id: "play:\(album.id)",
            kind: .playAlbum(albumID: album.id),
            title: "▶ \(strings.play)",
            detail: strings.albumSummary(album.year, songs),
            artworkAlbumID: album.id,
            indicator: .leading,
            isPlaying: playing.albumID == album.id
        )

        func songRow(_ song: Song, number: Int) -> CarPlayRow {
            // A selected song that's downloading shows CarPlay's spinner, so no
            // accessory competes with it.
            let accessory: CarPlayRow.Accessory = song.id == pendingSongID || isCached(song.id) ? .none : .cloud
            return CarPlayRow(
                id: "song:\(song.id)",
                kind: .song(songID: song.id, albumID: album.id),
                title: "\(number). \(song.name)",
                detail: LibraryFormat.artist(song.artistName),
                accessory: accessory,
                indicator: .trailing,
                isPlaying: playing.songID == song.id
            )
        }

        var remaining = max(0, limits.maximumItemCount - 1)
        var sections: [CarPlaySection]
        if album.hasMultipleDiscs(songs: songs) {
            sections = [CarPlaySection(rows: [playRow])]
            let byDisc = album.groupedByDisc(songs: songs)
            for disc in album.sortedDiscNumbers(songs: songs) where sections.count < limits.maximumSectionCount {
                let discSongs = (byDisc[disc] ?? []).prefix(remaining)
                guard !discSongs.isEmpty else { continue }
                remaining -= discSongs.count
                sections.append(CarPlaySection(
                    header: strings.disc(disc),
                    rows: discSongs.map { songRow($0, number: $0.trackNumber ?? 1) }
                ))
            }
        } else {
            let rows = songs.prefix(remaining).enumerated().map { songRow($1, number: $0 + 1) }
            sections = [CarPlaySection(rows: [playRow] + rows)]
        }
        return CarPlayListModel(title: album.name, sections: sections)
    }

    // MARK: - Rows

    static func albumRow(_ album: Album, playing: CarPlayPlaying) -> CarPlayRow {
        CarPlayRow(
            id: "album:\(album.id)",
            kind: .album(albumID: album.id),
            title: album.name,
            detail: LibraryFormat.artist(album.artistName),
            artworkAlbumID: album.id,
            indicator: .leading,
            isPlaying: playing.albumID == album.id
        )
    }

    private static func randomAlbumRow(_ strings: Strings) -> CarPlayRow {
        CarPlayRow(id: "random", kind: .randomAlbum, title: strings.randomAlbum, placeholderSymbol: "dice")
    }

    // MARK: - Grouping

    /// The section letter for an album: its artist's first letter, or "#".
    static func initial(of album: Album) -> String {
        let first = album.artistName.prefix(1).uppercased()
        return first.rangeOfCharacter(from: .letters) != nil ? first : "#"
    }

    /// Albums grouped by initial, groups in order with "#" (unknown artists,
    /// and names not starting with a letter) last, albums in their given order.
    static func groupedByInitial(_ albums: [Album]) -> [(letter: String, albums: [Album])] {
        Dictionary(grouping: albums, by: initial(of:))
            .sorted { first, second in
                if (first.key == "#") != (second.key == "#") { return second.key == "#" }
                return first.key < second.key
            }
            .map { (letter: $0.key, albums: $0.value) }
    }
}
