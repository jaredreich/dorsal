import SwiftUI

struct ContentView: View {
    @Environment(MusicService.self) private var musicService
    @Environment(AccountStore.self) private var accounts

    var body: some View {
        Group {
            if musicService.isAuthenticated {
                // Keyed by account so no navigation, search or other view state
                // carries over from the previous account.
                MainTabView()
                    .id(musicService.activeAccount?.id)
            } else if !accounts.accounts.isEmpty {
                NavigationStack {
                    AccountsView(mode: .picker)
                }
            } else {
                ServerSetupView(mode: .firstAccount)
            }
        }
    }
}
