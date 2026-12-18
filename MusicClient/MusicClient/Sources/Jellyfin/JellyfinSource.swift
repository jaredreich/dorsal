import Foundation
import UIKit

/// Jellyfin implementation of `MusicSource`.
@MainActor
final class JellyfinSource: MusicSource {
    let displayName = "Jellyfin"
    let capabilities = SourceCapabilities(supportsIncrementalSync: true)

    private let urlSession: URLSession

    init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    func authenticate(serverURL: String, username: String, password: String) async throws -> SourceSession {
        let response = try await makeAPI(serverURL: serverURL, userID: nil, token: nil)
            .authenticate(username: username, password: password)
        return SourceSession(
            serverURL: serverURL,
            serverID: response.serverID,
            username: username,
            userID: response.user.id,
            credential: response.accessToken
        )
    }

    func canRestore(_ session: SourceSession) -> Bool {
        // Every Jellyfin library request is scoped to the user ID.
        session.userID != nil && !session.credential.isEmpty && !session.serverURL.isEmpty
    }

    func fetchAllAlbums(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album] {
        let items = try await makeAPI(session).pagedItems(
            query: "IncludeItemTypes=MusicAlbum&Recursive=true&Fields=ProductionYear,DateCreated",
            progress: progress
        )
        return items.compactMap { $0.flatMap { JellyfinMapper.album(from: $0) } }
    }

    func fetchAllSongs(session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Song] {
        let items = try await makeAPI(session).pagedItems(
            query: "IncludeItemTypes=Audio&Recursive=true&Fields=MediaSources",
            progress: progress
        )
        return items.compactMap { $0.flatMap { JellyfinMapper.librarySong(from: $0) } }
    }

    func fetchAlbumsChanged(since date: Date, session: SourceSession, progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> [Album] {
        let since = JellyfinAPI.dateParameter(date)
        let items = try await makeAPI(session).pagedItems(
            query: "IncludeItemTypes=MusicAlbum&Recursive=true&Fields=ProductionYear,DateCreated&MinDateLastSaved=\(since)",
            progress: progress
        )
        return items.compactMap { $0.flatMap { JellyfinMapper.album(from: $0) } }
    }

    func fetchSongAlbumIDsChanged(since date: Date, session: SourceSession) async throws -> [String: String] {
        let since = JellyfinAPI.dateParameter(date)
        let items = try await makeAPI(session).pagedItems(
            query: "IncludeItemTypes=Audio&Recursive=true&Fields=&MinDateLastSaved=\(since)",
            progress: nil
        )
        var songAlbumMap: [String: String] = [:]
        for case let item? in items {
            if let id = item.id, let albumID = item.albumID {
                songAlbumMap[id] = albumID
            }
        }
        return songAlbumMap
    }

    func fetchAlbum(id: String, session: SourceSession) async throws -> Album? {
        let item = try await makeAPI(session).item(id: id)
        return JellyfinMapper.album(from: item)
    }

    func fetchSongs(albumID: String, session: SourceSession) async throws -> [Song] {
        let items = try await makeAPI(session).childItems(parentID: albumID)
        return items.compactMap { $0.flatMap { JellyfinMapper.albumSong(from: $0, albumID: albumID) } }
    }

    func audioRequest(for song: Song, quality: AudioQuality, session: SourceSession) -> URLRequest? {
        makeAPI(session).audioRequest(songID: song.id, bitrate: quality.bitrate)
    }

    func artworkRequest(albumID: String, revision: String?, session: SourceSession) -> URLRequest? {
        makeAPI(session).artworkRequest(itemID: albumID)
    }

    // MARK: - Helpers

    private func makeAPI(_ session: SourceSession) -> JellyfinAPI {
        makeAPI(serverURL: session.serverURL, userID: session.userID, token: session.credential)
    }

    private func makeAPI(serverURL: String, userID: String?, token: String?) -> JellyfinAPI {
        JellyfinAPI(
            serverURL: serverURL,
            userID: userID,
            token: token,
            deviceID: UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString,
            clientVersion: Versioning.version,
            urlSession: urlSession
        )
    }
}
