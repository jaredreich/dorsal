import Foundation
import Security

@MainActor
protocol CredentialStoring {
    func loadSession(for accountID: UUID) -> SourceSession?
    func save(_ session: SourceSession, for accountID: UUID)
    func clear(accountID: UUID)
}

@MainActor
final class KeychainCredentialStore: CredentialStoring {
    private let serviceName: String

    init(serviceName: String = "com.jaredreich.music") {
        self.serviceName = serviceName
    }

    func loadSession(for accountID: UUID) -> SourceSession? {
        guard let data = retrieve(Self.itemName(accountID)) else { return nil }
        do {
            return try JSONDecoder().decode(SourceSession.self, from: data)
        } catch {
            Log.app.error("Decoding stored credentials failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func save(_ session: SourceSession, for accountID: UUID) {
        let data: Data
        do {
            data = try JSONEncoder().encode(session)
        } catch {
            Log.app.error("Encoding credentials failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard store(Self.itemName(accountID), data) else {
            Log.app.error("Saving credentials to the keychain failed")
            return
        }
    }

    func clear(accountID: UUID) {
        delete(Self.itemName(accountID))
    }

    private static func itemName(_ accountID: UUID) -> String {
        "account.\(accountID.uuidString)"
    }


    private func store(_ account: String, _ data: Data) -> Bool {
        delete(account)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            // Readable after first unlock; never migrated to another device.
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
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else {
            if status != errSecItemNotFound {
                Log.app.error("Reading credentials from the keychain failed (\(status))")
            }
            return nil
        }
        guard let data = result as? Data else {
            Log.app.error("Stored credentials had an unexpected type")
            return nil
        }
        return data
    }

    private func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            Log.app.error("Removing credentials from the keychain failed (\(status))")
        }
    }
}
