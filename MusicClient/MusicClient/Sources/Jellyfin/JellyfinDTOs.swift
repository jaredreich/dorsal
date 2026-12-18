import Foundation

// Response shapes for the Jellyfin API. Decoding is deliberately lenient: a
// field with an unexpected type decodes as nil instead of failing the item, and
// an item that can't be decoded is skipped instead of failing the page. Mapping
// into app models (and deciding which fields are required) happens in
// JellyfinMapper.

struct JellyfinItemsResponse: Decodable, Sendable {
    /// Raw items; `nil` entries failed to decode. Kept so paging can count every
    /// item the server returned.
    let items: [JellyfinItem?]
    let totalRecordCount: Int?

    private enum CodingKeys: String, CodingKey {
        case items = "Items"
        case totalRecordCount = "TotalRecordCount"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        items = try container.decode([Lossy<JellyfinItem>].self, forKey: .items).map(\.value)
        totalRecordCount = try? container.decodeIfPresent(Int.self, forKey: .totalRecordCount)
    }
}

struct JellyfinItem: Decodable, Sendable, Equatable {
    var id: String?
    var name: String?
    var album: String?
    var albumID: String?
    var albumArtist: String?
    var artists: [String]?
    var runTimeTicks: Int64?
    var indexNumber: Int?
    var parentIndexNumber: Int?
    var mediaSources: [JellyfinMediaSource]?
    var productionYear: Int?
    var childCount: Int?
    var imageTags: [String: String]?
    var dateCreated: String?

    private enum CodingKeys: String, CodingKey {
        case id = "Id"
        case name = "Name"
        case album = "Album"
        case albumID = "AlbumId"
        case albumArtist = "AlbumArtist"
        case artists = "Artists"
        case runTimeTicks = "RunTimeTicks"
        case indexNumber = "IndexNumber"
        case parentIndexNumber = "ParentIndexNumber"
        case mediaSources = "MediaSources"
        case productionYear = "ProductionYear"
        case childCount = "ChildCount"
        case imageTags = "ImageTags"
        case dateCreated = "DateCreated"
    }

    init(id: String? = nil, name: String? = nil, album: String? = nil, albumID: String? = nil,
         albumArtist: String? = nil, artists: [String]? = nil, runTimeTicks: Int64? = nil,
         indexNumber: Int? = nil, parentIndexNumber: Int? = nil, mediaSources: [JellyfinMediaSource]? = nil,
         productionYear: Int? = nil, childCount: Int? = nil, imageTags: [String: String]? = nil,
         dateCreated: String? = nil) {
        self.id = id
        self.name = name
        self.album = album
        self.albumID = albumID
        self.albumArtist = albumArtist
        self.artists = artists
        self.runTimeTicks = runTimeTicks
        self.indexNumber = indexNumber
        self.parentIndexNumber = parentIndexNumber
        self.mediaSources = mediaSources
        self.productionYear = productionYear
        self.childCount = childCount
        self.imageTags = imageTags
        self.dateCreated = dateCreated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        album = try? c.decodeIfPresent(String.self, forKey: .album)
        albumID = try? c.decodeIfPresent(String.self, forKey: .albumID)
        albumArtist = try? c.decodeIfPresent(String.self, forKey: .albumArtist)
        artists = try? c.decodeIfPresent([String].self, forKey: .artists)
        runTimeTicks = try? c.decodeIfPresent(Int64.self, forKey: .runTimeTicks)
        indexNumber = try? c.decodeIfPresent(Int.self, forKey: .indexNumber)
        parentIndexNumber = try? c.decodeIfPresent(Int.self, forKey: .parentIndexNumber)
        mediaSources = try? c.decodeIfPresent([JellyfinMediaSource].self, forKey: .mediaSources)
        productionYear = try? c.decodeIfPresent(Int.self, forKey: .productionYear)
        childCount = try? c.decodeIfPresent(Int.self, forKey: .childCount)
        imageTags = try? c.decodeIfPresent([String: String].self, forKey: .imageTags)
        dateCreated = try? c.decodeIfPresent(String.self, forKey: .dateCreated)
    }
}

struct JellyfinMediaSource: Decodable, Sendable, Equatable {
    var eTag: String?

    private enum CodingKeys: String, CodingKey {
        case eTag = "ETag"
    }

    init(eTag: String?) {
        self.eTag = eTag
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        eTag = try? c.decodeIfPresent(String.self, forKey: .eTag)
    }
}

struct JellyfinAuthenticationResponse: Decodable, Sendable {
    struct User: Decodable, Sendable {
        let id: String
        private enum CodingKeys: String, CodingKey { case id = "Id" }
    }

    let accessToken: String
    let user: User
    let serverID: String?

    private enum CodingKeys: String, CodingKey {
        case accessToken = "AccessToken"
        case user = "User"
        case serverID = "ServerId"
    }
}
