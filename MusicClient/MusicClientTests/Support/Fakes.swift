import Foundation
@testable import MusicClient

enum TestData {
    static func song(_ id: String, album: String = "al", track: Int? = nil, disc: Int? = nil, duration: TimeInterval? = 180) -> Song {
        Song(id: id, name: "Song \(id)", artistName: "Artist", albumName: "Album \(album)", albumID: album,
             duration: duration, trackNumber: track, discNumber: disc, mediaTag: nil)
    }

    static func album(_ id: String, artist: String = "Artist", year: Int? = nil) -> Album {
        Album(id: id, name: "Album \(id)", artistName: artist, year: year)
    }
}

@MainActor
enum TestWait {
    static func until(timeout: Duration = .seconds(3),
                      interval: Duration = .milliseconds(10),
                      _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: interval)
        }
        return true
    }
}

extension MediaStore {
    func testDestinationURL(songID: String, fileExtension: String) -> URL {
        songsDirectory.appendingPathComponent("\(songID).\(fileExtension)")
    }
}

extension PlaybackCoordinator {
    var testIsInterrupted: Bool {
        state.interruption != .none
    }
}

@MainActor
final class InMemoryCredentialStore: CredentialStoring {
    var sessions: [UUID: SourceSession] = [:]

    func loadSession(for accountID: UUID) -> SourceSession? { sessions[accountID] }
    func save(_ session: SourceSession, for accountID: UUID) { sessions[accountID] = session }
    func clear(accountID: UUID) { sessions[accountID] = nil }
}

@MainActor
final class FakeSource: MusicSource {
    var displayName = "Fake"
    var capabilities = SourceCapabilities(supportsIncrementalSync: true)
    var acceptsRestore = true
    var lastAuthenticatedURL: String?
    var lastAudioQuality: AudioQuality?
    var albums: [Album] = []
    var songs: [Song] = []
    var authenticationError: Error?
    var userIDs: [String: String] = [:]
    var serverID: String? = "server-1"

    func authenticate(serverURL: String, username: String, password: String) async throws -> SourceSession {
        lastAuthenticatedURL = serverURL
        if let authenticationError { throw authenticationError }
        return SourceSession(serverURL: serverURL, serverID: serverID, username: username,
                             userID: userIDs[username] ?? "user-\(username)", credential: "token-\(username)")
    }

    func canRestore(_ session: SourceSession) -> Bool { acceptsRestore }

    var fetchDelay: Duration?

    func fetchAllAlbums(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album] {
        if let fetchDelay {
            try await Task.sleep(for: fetchDelay)
        }
        progress?(1)
        return albumsByUsername[session.username ?? ""] ?? albums
    }

    var albumsByUsername: [String: [Album]] = [:]

    func fetchAllSongs(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Song] {
        progress?(1)
        return songs
    }

    func fetchAlbumsChanged(since date: Date, session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album] {
        albums
    }

    func fetchSongAlbumIDsChanged(since date: Date, session: SourceSession) async throws -> [String: String] {
        [:]
    }

    func fetchAlbum(id: String, session: SourceSession) async throws -> Album? {
        albums.first { $0.id == id }
    }

    func fetchSongs(albumID: String, session: SourceSession) async throws -> [Song] {
        songs.filter { $0.albumID == albumID }
    }

    func audioRequest(for song: Song, quality: AudioQuality, session: SourceSession) -> URLRequest? {
        lastAudioQuality = quality
        return URLRequest(url: URL(string: "\(session.serverURL)/audio/\(song.id)")!)
    }

    func artworkRequest(albumID: String, revision: String?, session: SourceSession) -> URLRequest? {
        URLRequest(url: URL(string: "\(session.serverURL)/art/\(albumID)")!)
    }
}
