import SwiftUI

/// Remembered accounts. As a picker (no account signed in), tapping an account
/// switches to it or asks for its password; when managing (from Settings),
/// tapping opens its details.
struct AccountsView: View {
    enum Mode {
        case picker
        case manage
    }

    let mode: Mode
    var onAccountSessionAction: ((AccountSessionAction) -> Void)?

    @Environment(AppSession.self) private var session
    @Environment(AccountStore.self) private var accounts
    @State private var signInAccount: Account?
    @State private var isAddingAccount = false
    @State private var pendingAccountActivation: UUID?

    var body: some View {
        List {
            Section {
                ForEach(accounts.accounts) { account in
                    switch mode {
                    case .manage:
                        NavigationLink {
                            AccountDetailView(accountID: account.id, onAccountSessionAction: onAccountSessionAction)
                        } label: {
                            AccountRow(account: account)
                        }
                    case .picker:
                        Button {
                            select(account)
                        } label: {
                            AccountRow(account: account)
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }

            Section {
                Button("accounts.add") {
                    isAddingAccount = true
                }
            }
        }
        .navigationTitle(mode == .picker ? LocalizedStringKey("accounts.choose") : LocalizedStringKey("accounts.title"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $signInAccount, onDismiss: activatePendingAccount) { account in
            ServerSetupView(mode: .signIn(account)) { signedIn in
                pendingAccountActivation = signedIn.id
            }
        }
        .sheet(isPresented: $isAddingAccount, onDismiss: activatePendingAccount) {
            ServerSetupView(mode: .addAccount) { signedIn in
                pendingAccountActivation = signedIn.id
            }
        }
    }

    private func select(_ account: Account) {
        if accounts.isSignedIn(account.id) {
            Task { await session.perform(.switchTo(account.id)) }
        } else {
            signInAccount = account
        }
    }

    private func activatePendingAccount() {
        guard let accountID = pendingAccountActivation else { return }
        pendingAccountActivation = nil
        Task { await session.perform(.switchTo(accountID)) }
    }
}

struct AccountRow: View {
    let account: Account

    @Environment(AccountStore.self) private var accounts
    @Environment(\.appAccentColor) private var appAccent

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(account.username)
                    .lineLimit(1)
                Text(account.serverURL)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if !accounts.isSignedIn(account.id) {
                Text("accounts.signed_out")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if accounts.activeAccountID == account.id {
                Image(systemName: "checkmark")
                    .foregroundStyle(appAccent)
            }
        }
        .contentShape(Rectangle())
    }
}

/// One account: its details, offline storage, and account actions.
struct AccountDetailView: View {
    let accountID: UUID
    var onAccountSessionAction: ((AccountSessionAction) -> Void)?

    @Environment(AppSession.self) private var session
    @Environment(AccountStore.self) private var accounts
    @Environment(MusicService.self) private var musicService
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var storageBytes: Int?
    @State private var signInAccount: Account?
    @State private var pendingAccountActivation: UUID?
    @State private var showClearAlert = false
    @State private var showSignOutAlert = false
    @State private var showRemoveAlert = false

    var body: some View {
        if let account = accounts.account(id: accountID) {
            content(account)
        }
    }

    private func content(_ account: Account) -> some View {
        let isSignedIn = accounts.isSignedIn(account.id)
        let isActive = accounts.activeAccountID == account.id && isSignedIn
        return List {
            Section {
                LabeledContent("accounts.source", value: musicService.source(for: account.sourceType)?.displayName ?? account.sourceType.rawValue)
                LabeledContent("settings.account.server", value: account.serverURL)
                LabeledContent("settings.account.user", value: account.username)
                LabeledContent("settings.sync.last_synced") {
                    if let lastSync = isActive ? settings.lastSyncDate : settings.lastSyncDate(forAccount: account.id) {
                        Text(lastSync.formatted(date: .abbreviated, time: .shortened))
                    } else {
                        Text("accounts.never")
                    }
                }
                LabeledContent("accounts.offline_storage") {
                    if let storageBytes {
                        Text(LibraryFormat.bytes(storageBytes))
                    } else {
                        ProgressView()
                    }
                }
            }

            Section {
                if isSignedIn && !isActive {
                    Button("accounts.switch") {
                        performAccountAction(.switchTo(account.id))
                    }
                }
                if !isSignedIn {
                    Button("setup.sign_in.button") {
                        signInAccount = account
                    }
                }
                Button("accounts.clear_offline") {
                    showClearAlert = true
                }
                .foregroundStyle(.red)
                if isSignedIn {
                    Button("settings.account.sign_out") {
                        showSignOutAlert = true
                    }
                    .foregroundStyle(.red)
                }
                Button("accounts.remove", role: .destructive) {
                    showRemoveAlert = true
                }
            }
        }
        .navigationTitle(account.username)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: accountID) {
            storageBytes = await session.storageUsage(of: accountID)
        }
        .sheet(item: $signInAccount, onDismiss: activatePendingAccount) { account in
            ServerSetupView(mode: .signIn(account)) { signedIn in
                pendingAccountActivation = signedIn.id
            }
        }
        .alert("accounts.clear_offline", isPresented: $showClearAlert) {
            Button("common.cancel", role: .cancel) {}
            Button("common.clear", role: .destructive) {
                session.clearOfflineContent(account.id)
                Task { storageBytes = await session.storageUsage(of: account.id) }
            }
        } message: {
            Text("accounts.clear_offline_alert.message")
        }
        .alert("settings.account.sign_out", isPresented: $showSignOutAlert) {
            Button("common.cancel", role: .cancel) {}
            Button("settings.account.sign_out", role: .destructive) {
                if isActive {
                    performAccountAction(.signOut(account.id))
                } else {
                    Task { await session.signOut(account.id) }
                }
            }
        } message: {
            Text("settings.account.sign_out_alert.message")
        }
        .alert("accounts.remove", isPresented: $showRemoveAlert) {
            Button("common.cancel", role: .cancel) {}
            Button("accounts.remove", role: .destructive) {
                if isActive {
                    performAccountAction(.remove(account.id))
                } else {
                    Task {
                        dismiss()
                        await session.remove(account.id)
                    }
                }
            }
        } message: {
            Text("accounts.remove_alert.message")
        }
    }

    private func activatePendingAccount() {
        guard let accountID = pendingAccountActivation else { return }
        pendingAccountActivation = nil
        performAccountAction(.switchTo(accountID))
    }

    private func performAccountAction(_ action: AccountSessionAction) {
        if let onAccountSessionAction {
            onAccountSessionAction(action)
        } else {
            Task { await session.perform(action) }
        }
    }
}
