import Foundation
import Observation

/// The app-facing facade over the active account's `MusicSource`. Views and
/// managers use this; they never see a concrete source.
///
/// Holds the active account's session. Which account is active, and keeping
/// credentials, is `AppSession`'s and `AccountStore`'s job.
@MainActor
@Observable
final class MusicService {
    private(set) var session: SourceSession?
    private(set) var activeAccount: Account?

    var isAuthenticated: Bool { session != nil }
    var serverURL: String? { session?.serverURL }
    var username: String? { session?.username }
    var capabilities: SourceCapabilities { source.capabilities }

    /// Sends `true` when an account becomes active and `false` when none is.
    @ObservationIgnored let authenticationChanges = ChangeBroadcaster<Bool>()

    @ObservationIgnored private let sources: [SourceType: any MusicSource]
    @ObservationIgnored private let settings: AppSettings

    init(sources: [SourceType: any MusicSource], settings: AppSettings) {
        precondition(!sources.isEmpty, "MusicService needs at least one source")
        self.sources = sources
        self.settings = settings
    }

    /// The active account's source, or a default one before any account is
    /// active (for capabilities and display names).
    private var source: any MusicSource {
        if let type = activeAccount?.sourceType, let source = sources[type] {
            return source
        }
        return sources[.jellyfin] ?? sources.values.first!
    }

    func source(for type: SourceType) -> (any MusicSource)? {
        sources[type]
    }

    // MARK: - Session

    /// Signs in to a server without changing the active account.
    func authenticate(sourceType: SourceType, serverAddress: String, username: String, password: String) async throws -> SourceSession {
        guard let serverURL = ServerAddress.normalize(serverAddress) else {
            throw SourceError.invalidURL
        }
        guard let source = sources[sourceType] else { throw SourceError.unsupported }
        return try await source.authenticate(serverURL: serverURL, username: username, password: password)
    }

    /// Whether a stored session is usable by its source.
    func canRestore(_ session: SourceSession, sourceType: SourceType) -> Bool {
        sources[sourceType]?.canRestore(session) ?? false
    }

    func activate(_ account: Account, session: SourceSession) {
        activeAccount = account
        self.session = session
        authenticationChanges.send(true)
    }

    func deactivate() {
        guard session != nil || activeAccount != nil else { return }
        activeAccount = nil
        session = nil
        authenticationChanges.send(false)
    }

    // MARK: - Library

    func fetchAllAlbums(progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws -> [Album] {
        try await source.fetchAllAlbums(session: requireSession(), progress: progress)
    }

    func fetchAllSongs(progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws -> [Song] {
        try await source.fetchAllSongs(session: requireSession(), progress: progress)
    }

    func fetchAlbumsChanged(since date: Date, progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws -> [Album] {
        try await source.fetchAlbumsChanged(since: date, session: requireSession(), progress: progress)
    }

    func fetchSongAlbumIDsChanged(since date: Date) async throws -> [String: String] {
        try await source.fetchSongAlbumIDsChanged(since: date, session: requireSession())
    }

    func fetchAlbum(id: String) async throws -> Album? {
        try await source.fetchAlbum(id: id, session: requireSession())
    }

    func fetchSongs(albumID: String) async throws -> [Song] {
        try await source.fetchSongs(albumID: albumID, session: requireSession())
    }

    // MARK: - Media

    /// An authorized request that downloads the song's audio at the user's
    /// chosen quality, or nil when signed out.
    func audioRequest(for song: Song) -> URLRequest? {
        guard let session else { return nil }
        return source.audioRequest(for: song, quality: settings.audioQuality, session: session)
    }

    /// An authorized request for the album's artwork, or nil when signed out.
    func artworkRequest(albumID: String, revision: String?) -> URLRequest? {
        guard let session else { return nil }
        return source.artworkRequest(albumID: albumID, revision: revision, session: session)
    }

    private func requireSession() throws -> SourceSession {
        guard let session else { throw SourceError.notSignedIn }
        return session
    }
}
