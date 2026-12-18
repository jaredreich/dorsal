import Foundation

/// Credentials and identity for a signed-in source. Produced by
/// `MusicSource.authenticate`, persisted by `CredentialStoring`, and passed back
/// to the source on every request. The app treats every field as opaque.
struct SourceSession: Codable, Equatable, Sendable {
    var serverURL: String
    /// Stable identifier of the server, when the source reports one.
    var serverID: String?
    var username: String?
    var userID: String?
    /// Token, API key or other secret the source needs to authorize requests.
    var credential: String
    /// A second secret some sources need alongside `credential` (a salt, for
    /// example); nil when unused.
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

/// What a source can do. Views and managers branch on these, never on which
/// backend is active.
struct SourceCapabilities: Equatable, Sendable {
    /// The source can list albums and songs changed since a date, which is what
    /// Quick Sync needs.
    var supportsIncrementalSync: Bool
    /// The source accepts an API key as the password with an empty username.
    var supportsAPIKeySignIn: Bool = false
}

/// Errors every source maps its failures into.
enum SourceError: Error, Equatable, Sendable {
    /// The server address isn't a usable http(s) URL.
    case invalidURL
    /// The server rejected the credentials (HTTP 401/403).
    case invalidCredentials
    /// The server couldn't be reached (DNS, offline, refused, timed out, TLS).
    case serverUnreachable
    /// The server answered with a non-success status other than 401/403.
    case serverError(statusCode: Int)
    /// The server answered, but not in the expected format.
    case unexpectedResponse
    /// There is no signed-in session.
    case notSignedIn
    /// The source doesn't support this operation (see `SourceCapabilities`).
    case unsupported
}

/// A music backend: authentication, library listing, and the requests needed to
/// download audio. Implementations live under `Sources/<backend>/`, and nothing
/// outside that folder may depend on a concrete implementation.
///
/// Sources are stateless with respect to the session: the app owns the session
/// and passes it to each call.
@MainActor
protocol MusicSource: AnyObject {
    var displayName: String { get }
    var capabilities: SourceCapabilities { get }

    /// Signs in and returns a session. `serverURL` is already normalized.
    func authenticate(serverURL: String, username: String, password: String) async throws -> SourceSession

    /// Whether a persisted session has everything this source needs.
    func canRestore(_ session: SourceSession) -> Bool

    /// Every album in the library. `progress` receives values in 0...1.
    func fetchAllAlbums(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album]

    /// Every song in the library. `progress` receives values in 0...1.
    func fetchAllSongs(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Song]

    /// Albums added or changed since `date`. Throws `SourceError.unsupported`
    /// when `capabilities.supportsIncrementalSync` is false.
    func fetchAlbumsChanged(since date: Date, session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album]

    /// Song ID → album ID for songs added or changed since `date`. Throws
    /// `SourceError.unsupported` when incremental sync isn't supported.
    func fetchSongAlbumIDsChanged(since date: Date, session: SourceSession) async throws -> [String: String]

    func fetchAlbum(id: String, session: SourceSession) async throws -> Album?

    func fetchSongs(albumID: String, session: SourceSession) async throws -> [Song]

    /// A complete, authorized request that downloads the song's audio file.
    func audioRequest(for song: Song, quality: AudioQuality, session: SourceSession) -> URLRequest?

    /// A complete, authorized request for the album's artwork image.
    /// `revision` is the album's `artworkRevision`, which some sources need
    /// to address the image.
    func artworkRequest(albumID: String, revision: String?, session: SourceSession) -> URLRequest?
}
