import Foundation

enum SharedStorage {
    static let appGroupID = "group.com.jaredreich.shared"
    static let activeAccountKey = "activeAccountID"

    static var groupDefaults: UserDefaults? {
        UserDefaults(suiteName: appGroupID)
    }

    static func storageRoot() -> URL {
        let fileManager = FileManager.default
        if let container = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) {
            return container.appendingPathComponent("Storage", isDirectory: true)
        }
        return fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Storage", isDirectory: true)
    }

    static func accountRoot(_ accountID: UUID, storageRoot: URL = storageRoot()) -> URL {
        storageRoot
            .appendingPathComponent("Accounts", isDirectory: true)
            .appendingPathComponent(accountID.uuidString, isDirectory: true)
    }

    static func activeAccountRoot() -> URL? {
        guard let value = groupDefaults?.string(forKey: activeAccountKey),
              let accountID = UUID(uuidString: value) else { return nil }
        return accountRoot(accountID)
    }
}
