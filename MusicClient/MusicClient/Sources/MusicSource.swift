import Foundation

struct SourceSession: Codable, Equatable, Sendable {
    var serverURL: String
    var serverID: String?
    var username: String?
    var userID: String?
    var credential: String
    var credentialExtra: String?

    init(serverURL: String, serverID: String? = nil, username: String?, userID: String?,
         credential: String, credentialExtra: String? = nil) {
        self.serverURL = serverURL
        self.serverID = serverID
        self.username = username
        self.userID = userID
        self.credential = credential
        self.credentialExtra = credentialExtra
    }
}

struct SourceCapabilities: Equatable, Sendable {
    var supportsIncrementalSync: Bool
    var supportsAPIKeySignIn: Bool = false
}

enum SourceError: Error, Equatable, Sendable {
    case invalidURL
    case invalidCredentials
    case serverUnreachable
    case serverError(statusCode: Int)
    case unexpectedResponse
    case notSignedIn
    case unsupported
}

@MainActor
protocol MusicSource: AnyObject {
    var displayName: String { get }
    var capabilities: SourceCapabilities { get }

    func authenticate(serverURL: String, username: String, password: String) async throws -> SourceSession

    func canRestore(_ session: SourceSession) -> Bool

    func fetchAllAlbums(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album]

    func fetchAllSongs(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Song]

    func fetchAlbumsChanged(since date: Date, session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album]

    func fetchSongAlbumIDsChanged(since date: Date, session: SourceSession) async throws -> [String: String]

    func fetchAlbum(id: String, session: SourceSession) async throws -> Album?

    func fetchSongs(albumID: String, session: SourceSession) async throws -> [Song]

    func audioRequest(for song: Song, quality: AudioQuality, session: SourceSession) -> URLRequest?

    func artworkRequest(albumID: String, revision: String?, session: SourceSession) -> URLRequest?
}
