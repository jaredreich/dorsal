import Foundation

enum SourceType: String, Codable, CaseIterable, Sendable {
    case jellyfin
    case navidrome
}

struct Account: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let sourceType: SourceType
    var serverURL: String
    var serverID: String?
    var userID: String?
    var username: String
    var lastUsedAt: Date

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
