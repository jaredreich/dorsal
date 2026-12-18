import Foundation

/// One CarPlay list row, as plain data. The renderer turns these into
/// `CPListItem`s; equality decides what needs updating.
struct CarPlayRow: Equatable, Sendable, Identifiable {
    enum Kind: Equatable, Sendable {
        /// Opens the album.
        case album(albumID: String)
        /// Plays the album from the first song.
        case playAlbum(albumID: String)
        /// Plays the album from this song.
        case song(songID: String, albumID: String)
        /// Opens a random album from the library.
        case randomAlbum
        /// Opens the albums in `filter` whose artist starts with this letter.
        case letter(String, filter: FilterOption)
        /// Informational, not selectable.
        case message
    }

    enum Accessory: Equatable, Sendable {
        case none
        /// The song isn't downloaded yet.
        case cloud
        case disclosure
    }

    enum Indicator: Equatable, Sendable {
        case none
        case leading
        case trailing
    }

    var id: String
    var kind: Kind
    var title: String
    var detail: String?
    /// Album whose artwork the row shows.
    var artworkAlbumID: String?
    /// SF Symbol for a generated placeholder image (rows without artwork).
    var placeholderSymbol: String?
    var accessory: Accessory = .none
    var indicator: Indicator = .none
    var isPlaying = false

    /// Whether only properties CarPlay updates in place differ (accessory,
    /// artwork). Anything else needs a freshly installed row.
    func differsOnlyInPlace(from other: CarPlayRow) -> Bool {
        var adjusted = other
        adjusted.accessory = accessory
        adjusted.artworkAlbumID = artworkAlbumID
        adjusted.placeholderSymbol = placeholderSymbol
        return adjusted == self
    }
}

struct CarPlaySection: Equatable, Sendable {
    var header: String?
    var indexTitle: String?
    var rows: [CarPlayRow]
}

struct CarPlayListModel: Equatable, Sendable {
    var title: String
    var sections: [CarPlaySection]

    var rowCount: Int { sections.reduce(0) { $0 + $1.rows.count } }

    /// Section headers and row IDs, in order: what has to match for rows to be
    /// updated without replacing the sections.
    var structure: [[String]] {
        sections.map { [($0.header ?? "") + "|" + ($0.indexTitle ?? "")] + $0.rows.map(\.id) }
    }
}

/// CarPlay's per-template limits, read from `CPListTemplate` at runtime.
struct CarPlayLimits: Equatable, Sendable {
    var maximumItemCount: Int
    var maximumSectionCount: Int
}

/// What's playing, as far as row indicators are concerned. Both nil while
/// paused: CarPlay shows indicators only during playback.
struct CarPlayPlaying: Equatable, Sendable {
    var songID: String?
    var albumID: String?

    init(songID: String? = nil, albumID: String? = nil) {
        self.songID = songID
        self.albumID = albumID
    }

    init(_ snapshot: PlaybackSnapshot) {
        if snapshot.isPlaying, let song = snapshot.currentSong {
            songID = song.id
            albumID = song.albumID
        }
    }
}

/// How a playback request made from CarPlay ends, judged from the playback
/// snapshot.
/// What tapping a song row does.
enum CarPlaySongTap: Equatable, Sendable {
    /// It's the current song and playing (or starting): just show Now Playing.
    case showNowPlaying
    /// It's the current song but not playing (restored, paused, or its load
    /// failed): play it and show Now Playing.
    case resumeAndShowNowPlaying
    /// Another song: start it (the row spins while it downloads).
    case play

    static func evaluate(songID: String, snapshot: PlaybackSnapshot) -> CarPlaySongTap {
        guard snapshot.currentSong?.id == songID else { return .play }
        let isStarting = snapshot.intent == .play && (snapshot.isLoading || snapshot.isPlaying)
        return snapshot.isPlaying || isStarting ? .showNowPlaying : .resumeAndShowNowPlaying
    }
}

enum CarPlayRequestOutcome: Equatable, Sendable {
    /// Still loading.
    case waiting
    /// Playback started for this request.
    case started
    /// Failed, ended paused, or superseded by a newer load.
    case ended

    /// - Parameter requestSelection: `snapshot.selectionID` right after the
    ///   request was made.
    static func evaluate(requestSelection: Int, snapshot: PlaybackSnapshot) -> CarPlayRequestOutcome {
        if snapshot.selectionID != requestSelection || snapshot.preparationFailed {
            return .ended
        }
        if snapshot.pendingSong != nil {
            // Downloading while the previous song keeps playing.
            return .waiting
        }
        if snapshot.isPlaying {
            return .started
        }
        if snapshot.isPrepared && !snapshot.isLoading {
            // Finished loading but paused (paused during the download).
            return .ended
        }
        return .waiting
    }
}
