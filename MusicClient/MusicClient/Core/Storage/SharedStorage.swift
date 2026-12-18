import Foundation

/// Locations shared by the app and the Siri extension.
enum SharedStorage {
    static let appGroupID = "group.com.jaredreich.shared"
    /// App-group defaults key holding the active account's UUID, so the
    /// extension searches the right library.
    static let activeAccountKey = "activeAccountID"

    static var groupDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }

    /// `<app group>/Storage`, or Documents/Storage when the group is
    /// unavailable.
    static func storageRoot() -> URL {
        let fileManager = FileManager.default
        if let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return container.appendingPathComponent("Storage", isDirectory: true)
        }
        return fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Storage", isDirectory: true)
    }

    /// `Storage/Accounts/<uuid>`: everything that belongs to one account.
    static func accountRoot(_ accountID: UUID, storageRoot: URL = storageRoot()) -> URL {
        storageRoot
            .appendingPathComponent("Accounts", isDirectory: true)
            .appendingPathComponent(accountID.uuidString, isDirectory: true)
    }

    /// The active account's root, as recorded for the extension.
    static func activeAccountRoot() -> URL? {
        guard let value = groupDefaults?.string(forKey: activeAccountKey),
              let accountID = UUID(uuidString: value) else { return nil }
        return accountRoot(accountID)
    }
}
