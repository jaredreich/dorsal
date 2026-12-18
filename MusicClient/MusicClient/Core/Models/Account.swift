import Foundation

/// Which backend an account talks to. Account identity only: library, playback
/// and CarPlay code never branch on it.
enum SourceType: String, Codable, CaseIterable, Sendable {
    case jellyfin
    case navidrome
}

/// A remembered account. The UUID is the only key for its credentials and
/// storage; server and user fields are metadata used to recognize the same
/// account on a later sign-in.
struct Account: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let sourceType: SourceType
    var serverURL: String
    var serverID: String?
    var userID: String?
    var username: String
    var lastUsedAt: Date

    /// Whether a sign-in with these details is the same account: same source,
    /// same server (by server ID when both have one, otherwise by URL), and same
    /// user (by user ID when both have one, otherwise by username).
    func matches(sourceType: SourceType, serverURL: String, serverID: String?, userID: String?, username: String) -> Bool {
        guard sourceType == self.sourceType else { return false }
        let sameServer: Bool
        if let serverID, let ownServerID = self.serverID {
            sameServer = serverID == ownServerID
        } else {
            sameServer = Self.normalized(serverURL) == Self.normalized(self.serverURL)
        }
        let sameUser: Bool
        if let userID, let ownUserID = self.userID {
            sameUser = userID == ownUserID
        } else {
            sameUser = username.lowercased() == self.username.lowercased()
        }
        return sameServer && sameUser
    }

    private static func normalized(_ url: String) -> String {
        var value = url.lowercased()
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}
