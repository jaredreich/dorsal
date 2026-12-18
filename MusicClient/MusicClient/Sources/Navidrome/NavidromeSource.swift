import Foundation

/// Navidrome (Subsonic API) implementation of `MusicSource`.
///
/// Sign in with a username and password (token + salt auth), or leave the
/// username empty and enter an API key as the password.
@MainActor
final class NavidromeSource: MusicSource {
    let displayName = "Navidrome"
    /// Subsonic has no reliable "changed since" listing, so no Quick Sync.
    let capabilities = SourceCapabilities(supportsIncrementalSync: false, supportsAPIKeySignIn: true)

    private let urlSession: URLSession

    init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    func authenticate(serverURL: String, username: String, password: String) async throws -> SourceSession {
        let api = NavidromeAPI(serverURL: serverURL, credentials: nil, urlSession: urlSession)
        let trimmedUsername = username.trimmingCharacters(in: .whitespaces)
        if trimmedUsername.isEmpty {
            // API key login: the key names its user.
            let resolvedUsername = try await api.username(forAPIKey: password)
            try await api.ping(credentials: .apiKey(password))
            return SourceSession(serverURL: serverURL, username: resolvedUsername, userID: nil, credential: password)
        }
        let salt = NavidromeAPI.makeSalt()
        let token = NavidromeAPI.token(password: password, salt: salt)
        try await api.ping(credentials: .token(username: trimmedUsername, token: token, salt: salt))
        return SourceSession(serverURL: serverURL, username: trimmedUsername, userID: nil, credential: token, credentialExtra: salt)
    }

    func canRestore(_ session: SourceSession) -> Bool {
        !session.serverURL.isEmpty && !session.credential.isEmpty && Self.credentials(session) != nil
    }

    func fetchAllAlbums(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album] {
        try await api(session).allAlbums(progress: progress).compactMap { $0.flatMap(NavidromeMapper.album(from:)) }
    }

    func fetchAllSongs(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Song] {
        try await api(session).allSongs(progress: progress).compactMap { $0.flatMap { NavidromeMapper.song(from: $0) } }
    }

    func fetchAlbumsChanged(since date: Date, session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album] {
        throw SourceError.unsupported
    }

    func fetchSongAlbumIDsChanged(since date: Date, session: SourceSession) async throws -> [String: String] {
        throw SourceError.unsupported
    }

    func fetchAlbum(id: String, session: SourceSession) async throws -> Album? {
        try await api(session).album(id: id).flatMap { NavidromeMapper.album(from: $0.album) }
    }

    func fetchSongs(albumID: String, session: SourceSession) async throws -> [Song] {
        guard let detail = try await api(session).album(id: albumID) else { return [] }
        return detail.songs.compactMap { $0.flatMap { NavidromeMapper.song(from: $0, albumID: albumID, albumName: detail.album.name) } }
    }

    func audioRequest(for song: Song, quality: AudioQuality, session: SourceSession) -> URLRequest? {
        api(session).streamRequest(songID: song.id)
    }

    func artworkRequest(albumID: String, revision: String?, session: SourceSession) -> URLRequest? {
        // Artwork is addressed by the album's exact coverArt value.
        guard let coverArt = revision else { return nil }
        return api(session).coverArtRequest(coverArtID: coverArt, size: 500)
    }

    // MARK: - Helpers

    private func api(_ session: SourceSession) -> NavidromeAPI {
        NavidromeAPI(serverURL: session.serverURL, credentials: Self.credentials(session), urlSession: urlSession)
    }

    static func credentials(_ session: SourceSession) -> NavidromeAPI.Credentials? {
        if let salt = session.credentialExtra {
            guard let username = session.username else { return nil }
            return .token(username: username, token: session.credential, salt: salt)
        }
        return .apiKey(session.credential)
    }
}
