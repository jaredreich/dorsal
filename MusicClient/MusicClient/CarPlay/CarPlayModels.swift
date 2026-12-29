import Foundation

struct CarPlayRow: Equatable, Sendable, Identifiable {
    enum Kind: Equatable, Sendable {
        case album(albumID: String)
        case playAlbum(albumID: String)
        case song(songID: String, albumID: String)
        case randomAlbum
        case letter(String, filter: FilterOption)
        case message
    }

    enum Accessory: Equatable, Sendable {
        case none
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
    var artworkAlbumID: String?
    var placeholderSymbol: String?
    var accessory: Accessory = .none
    var indicator: Indicator = .none
    var isPlaying = false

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

    var structure: [[String]] {
        sections.map { [($0.header ?? "") + "|" + ($0.indexTitle ?? "")] + $0.rows.map(\.id) }
    }
}

struct CarPlayLimits: Equatable, Sendable {
    var maximumItemCount: Int
    var maximumSectionCount: Int
}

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

enum CarPlaySongTap: Equatable, Sendable {
    case showNowPlaying
    case resumeAndShowNowPlaying
    case play

    static func evaluate(songID: String, snapshot: PlaybackSnapshot) -> CarPlaySongTap {
        guard snapshot.currentSong?.id == songID else { return .play }
        let isStarting = snapshot.intent == .play && (snapshot.isLoading || snapshot.isPlaying)
        return snapshot.isPlaying || isStarting ? .showNowPlaying : .resumeAndShowNowPlaying
    }
}

enum CarPlayAlbumPlayTap: Equatable, Sendable {
    case showNowPlaying
    case play

    static func evaluate(albumID: String, snapshot: PlaybackSnapshot) -> CarPlayAlbumPlayTap {
        snapshot.isPlaying && snapshot.currentSong?.albumID == albumID ? .showNowPlaying : .play
    }
}

enum CarPlayRequestOutcome: Equatable, Sendable {
    case waiting
    case started
    case ended

    static func evaluate(requestSelection: Int, snapshot: PlaybackSnapshot) -> CarPlayRequestOutcome {
        if snapshot.selectionID != requestSelection || snapshot.preparationFailed {
            return .ended
        }
        if snapshot.pendingSong != nil {
            return .waiting
        }
        if snapshot.isPlaying {
            return .started
        }
        if snapshot.isPrepared && !snapshot.isLoading {
            return .ended
        }
        return .waiting
    }
}
