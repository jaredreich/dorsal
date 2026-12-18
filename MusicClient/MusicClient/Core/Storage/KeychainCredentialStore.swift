import Foundation
import Security

/// Persists each account's `SourceSession`.
@MainActor
protocol CredentialStoring {
    func loadSession(for accountID: UUID) -> SourceSession?
    func save(_ session: SourceSession, for accountID: UUID)
    func clear(accountID: UUID)
    /// The single sign-in saved by versions before accounts existed.
    func loadLegacySession() -> SourceSession?
    func clearLegacySession()
}

/// Keychain-backed credential storage: one item per account, under
/// `account.<uuid>`.
@MainActor
final class KeychainCredentialStore: CredentialStoring {
    private let serviceName: String

    /// Keys used before accounts existed.
    private enum LegacyKey: String, CaseIterable {
        case serverURL = "serverUrl"
        case credential = "accessToken"
        case userID = "userId"
        case username = "username"
    }

    init(serviceName: String = "com.jaredreich.music") {
        self.serviceName = serviceName
    }

    func loadSession(for accountID: UUID) -> SourceSession? {
        guard let data = retrieve(Self.itemName(accountID)) else { return nil }
        return try? JSONDecoder().decode(SourceSession.self, from: data)
    }

    func save(_ session: SourceSession, for accountID: UUID) {
        guard let data = try? JSONEncoder().encode(session), store(Self.itemName(accountID), data) else {
            Log.app.error("Saving credentials to the keychain failed")
            return
        }
    }

    func clear(accountID: UUID) {
        delete(Self.itemName(accountID))
    }

    func loadLegacySession() -> SourceSession? {
        func string(_ key: LegacyKey) -> String? {
            retrieve(key.rawValue).flatMap { String(data: $0, encoding: .utf8) }
        }
        guard let serverURL = string(.serverURL), let credential = string(.credential) else { return nil }
        return SourceSession(serverURL: serverURL, serverID: nil, username: string(.username),
                             userID: string(.userID), credential: credential)
    }

    func clearLegacySession() {
        for key in LegacyKey.allCases {
            delete(key.rawValue)
        }
    }

    private static func itemName(_ accountID: UUID) -> String {
        "account.\(accountID.uuidString)"
    }

    // MARK: - Keychain

    private func store(_ account: String, _ data: Data) -> Bool {
        delete(account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            // Readable after first unlock (CarPlay and background playback need it
            // while locked), never restored to another device from a backup.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    private func retrieve(_ account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    private func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
