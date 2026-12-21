import Foundation
import Observation

@MainActor
@Observable
final class AccountStore {
    private(set) var accounts: [Account] = []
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

    @discardableResult
    func recordSignIn(sourceType: SourceType, session: SourceSession) -> Account {
        let username = session.username ?? ""
        var list = settings.accounts
        let account: Account
        if let index = list.firstIndex(where: {
            $0.matches(sourceType: sourceType, serverURL: session.serverURL, serverID: session.serverID,
                       userID: session.userID, username: username)
        }) {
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

    func signOut(_ accountID: UUID) {
        credentials.clear(accountID: accountID)
        reload()
    }

    func remove(_ accountID: UUID) {
        credentials.clear(accountID: accountID)
        settings.removeAccountScopedValues(accountID)
        settings.accounts.removeAll { $0.id == accountID }
        reload()
    }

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
