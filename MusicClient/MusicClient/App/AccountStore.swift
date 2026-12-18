import Foundation
import Observation

/// Remembered accounts and their credentials.
///
/// Accounts are keyed by an opaque UUID generated when first added. Signing in
/// again to the same server and user reuses that UUID (and so its downloads);
/// a different user or server gets a new one.
@MainActor
@Observable
final class AccountStore {
    /// Most recently used first.
    private(set) var accounts: [Account] = []
    /// Accounts with stored credentials.
    private(set) var signedInAccountIDs: Set<UUID> = []

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let credentials: any CredentialStoring

    init(settings: AppSettings, credentials: any CredentialStoring) {
        self.settings = settings
        self.credentials = credentials
        reload()
    }

    var activeAccountID: UUID? { settings.activeAccountID }

    func account(id: UUID) -> Account? {
        accounts.first { $0.id == id }
    }

    func session(for accountID: UUID) -> SourceSession? {
        credentials.loadSession(for: accountID)
    }

    func isSignedIn(_ accountID: UUID) -> Bool {
        signedInAccountIDs.contains(accountID)
    }

    /// Records a successful sign-in: updates the matching account (or creates
    /// one) and stores its credentials.
    @discardableResult
    func recordSignIn(sourceType: SourceType, session: SourceSession) -> Account {
        let username = session.username ?? ""
        var list = settings.accounts
        let account: Account
        if let index = list.firstIndex(where: {
            $0.matches(sourceType: sourceType, serverURL: session.serverURL, serverID: session.serverID,
                       userID: session.userID, username: username)
        }) {
            // Same account: keep its UUID, refresh what may have changed (a new
            // server address with the same server ID, for example).
            list[index].serverURL = session.serverURL
            list[index].serverID = session.serverID ?? list[index].serverID
            list[index].userID = session.userID ?? list[index].userID
            list[index].username = username
            list[index].lastUsedAt = Date()
            account = list[index]
        } else {
            account = Account(id: UUID(), sourceType: sourceType, serverURL: session.serverURL,
                              serverID: session.serverID, userID: session.userID, username: username,
                              lastUsedAt: Date())
            list.append(account)
        }
        credentials.save(session, for: account.id)
        settings.accounts = list
        reload()
        return account
    }

    func markUsed(_ accountID: UUID) {
        guard let index = settings.accounts.firstIndex(where: { $0.id == accountID }) else { return }
        settings.accounts[index].lastUsedAt = Date()
        reload()
    }

    /// Forgets the credentials; the account and its offline content stay.
    func signOut(_ accountID: UUID) {
        credentials.clear(accountID: accountID)
        reload()
    }

    /// Forgets the account entirely (credentials and library state). Deleting
    /// its files is the caller's job.
    func remove(_ accountID: UUID) {
        credentials.clear(accountID: accountID)
        settings.removeAccountScopedValues(accountID)
        settings.accounts.removeAll { $0.id == accountID }
        reload()
    }

    /// Turns the sign-in saved by versions before accounts existed into the
    /// first account. Returns it, or nil when there's nothing to adopt.
    func adoptLegacySignInIfNeeded() -> Account? {
        guard settings.accounts.isEmpty, let legacy = credentials.loadLegacySession() else { return nil }
        let account = recordSignIn(sourceType: .jellyfin, session: legacy)
        credentials.clearLegacySession()
        settings.adoptLegacyLibraryState(into: account.id)
        Log.app.info("Adopted the existing sign-in as the first account")
        return account
    }

    private func reload() {
        accounts = settings.accounts.sorted { $0.lastUsedAt > $1.lastUsedAt }
        signedInAccountIDs = Set(accounts.map(\.id).filter { credentials.loadSession(for: $0) != nil })
    }
}
