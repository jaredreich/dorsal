import Foundation

// Response shapes for the Subsonic API as served by Navidrome. Decoding is
// lenient like the other sources' DTOs: odd field types decode as nil, undecodable
// items are skipped, and required fields are decided in NavidromeMapper.

/// The `subsonic-response` envelope every endpoint returns.
struct SubsonicEnvelope<Payload: Decodable & Sendable>: Decodable, Sendable {
    let response: SubsonicResponse<Payload>

    private enum CodingKeys: String, CodingKey {
        case response = "subsonic-response"
    }
}

struct SubsonicResponse<Payload: Decodable & Sendable>: Decodable, Sendable {
    let status: String
    let error: SubsonicErrorDTO?
    let payload: Payload?

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: Key.self)
        status = (try? container.decode(String.self, forKey: Key(stringValue: "status"))) ?? "failed"
        error = try? container.decodeIfPresent(SubsonicErrorDTO.self, forKey: Key(stringValue: "error"))
        // Each endpoint nests its payload under its own key (albumList2,
        // album, searchResult3, tokenInfo…); the payload type names it.
        if let payloadKey = (Payload.self as? SubsonicPayload.Type)?.payloadKey {
            payload = try? container.decodeIfPresent(Payload.self, forKey: Key(stringValue: payloadKey))
        } else {
            payload = nil
        }
    }

    var isOK: Bool { status == "ok" }
}

/// A payload type that knows the key it's nested under.
protocol SubsonicPayload {
    static var payloadKey: String { get }
}

/// For endpoints without a payload (ping).
struct SubsonicEmpty: Decodable, Sendable, SubsonicPayload {
    static let payloadKey = "__none__"
}

struct SubsonicErrorDTO: Decodable, Sendable, Equatable {
    let code: Int
    let message: String?
}

struct SubsonicTokenInfo: Decodable, Sendable, SubsonicPayload {
    static let payloadKey = "tokenInfo"
    let username: String?
}

struct SubsonicAlbumList: Decodable, Sendable, SubsonicPayload {
    static let payloadKey = "albumList2"
    let albums: [SubsonicAlbum?]

    private enum CodingKeys: String, CodingKey { case album }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        albums = ((try? container.decodeIfPresent([Lossy<SubsonicAlbum>].self, forKey: .album)) ?? nil)?.map(\.value) ?? []
    }
}

struct SubsonicAlbumDetail: Decodable, Sendable, SubsonicPayload {
    static let payloadKey = "album"
    let album: SubsonicAlbum
    let songs: [SubsonicSong?]

    private enum CodingKeys: String, CodingKey { case song }

    init(from decoder: Decoder) throws {
        album = try SubsonicAlbum(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        songs = ((try? container.decodeIfPresent([Lossy<SubsonicSong>].self, forKey: .song)) ?? nil)?.map(\.value) ?? []
    }
}

struct SubsonicSearchResult: Decodable, Sendable, SubsonicPayload {
    static let payloadKey = "searchResult3"
    let songs: [SubsonicSong?]

    private enum CodingKeys: String, CodingKey { case song }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        songs = ((try? container.decodeIfPresent([Lossy<SubsonicSong>].self, forKey: .song)) ?? nil)?.map(\.value) ?? []
    }
}

struct SubsonicAlbum: Decodable, Sendable, Equatable {
    var id: String?
    var name: String?
    var artist: String?
    var year: Int?
    var songCount: Int?
    var created: String?
    var coverArt: String?

    private enum CodingKeys: String, CodingKey {
        case id, name, artist, year, songCount, created, coverArt
    }

    init(id: String? = nil, name: String? = nil, artist: String? = nil, year: Int? = nil,
         songCount: Int? = nil, created: String? = nil, coverArt: String? = nil) {
        self.id = id
        self.name = name
        self.artist = artist
        self.year = year
        self.songCount = songCount
        self.created = created
        self.coverArt = coverArt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        artist = try? c.decodeIfPresent(String.self, forKey: .artist)
        year = try? c.decodeIfPresent(Int.self, forKey: .year)
        songCount = try? c.decodeIfPresent(Int.self, forKey: .songCount)
        created = try? c.decodeIfPresent(String.self, forKey: .created)
        coverArt = try? c.decodeIfPresent(String.self, forKey: .coverArt)
    }
}

struct SubsonicSong: Decodable, Sendable, Equatable {
    var id: String?
    var title: String?
    var album: String?
    var albumID: String?
    var artist: String?
    var track: Int?
    var discNumber: Int?
    var duration: Int?
    var size: Int64?
    var suffix: String?
    var bitRate: Int?
    var bitDepth: Int?
    var samplingRate: Int?
    var channelCount: Int?

    private enum CodingKeys: String, CodingKey {
        case id, title, album, artist, track, discNumber, duration, size, suffix, bitRate, bitDepth, samplingRate, channelCount
        case albumID = "albumId"
    }

    init(id: String? = nil, title: String? = nil, album: String? = nil, albumID: String? = nil, artist: String? = nil,
         track: Int? = nil, discNumber: Int? = nil, duration: Int? = nil, size: Int64? = nil, suffix: String? = nil,
         bitRate: Int? = nil, bitDepth: Int? = nil, samplingRate: Int? = nil, channelCount: Int? = nil) {
        self.id = id
        self.title = title
        self.album = album
        self.albumID = albumID
        self.artist = artist
        self.track = track
        self.discNumber = discNumber
        self.duration = duration
        self.size = size
        self.suffix = suffix
        self.bitRate = bitRate
        self.bitDepth = bitDepth
        self.samplingRate = samplingRate
        self.channelCount = channelCount
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        title = try? c.decodeIfPresent(String.self, forKey: .title)
        album = try? c.decodeIfPresent(String.self, forKey: .album)
        albumID = try? c.decodeIfPresent(String.self, forKey: .albumID)
        artist = try? c.decodeIfPresent(String.self, forKey: .artist)
        track = try? c.decodeIfPresent(Int.self, forKey: .track)
        discNumber = try? c.decodeIfPresent(Int.self, forKey: .discNumber)
        duration = try? c.decodeIfPresent(Int.self, forKey: .duration)
        size = try? c.decodeIfPresent(Int64.self, forKey: .size)
        suffix = try? c.decodeIfPresent(String.self, forKey: .suffix)
        bitRate = try? c.decodeIfPresent(Int.self, forKey: .bitRate)
        bitDepth = try? c.decodeIfPresent(Int.self, forKey: .bitDepth)
        samplingRate = try? c.decodeIfPresent(Int.self, forKey: .samplingRate)
        channelCount = try? c.decodeIfPresent(Int.self, forKey: .channelCount)
    }
}
