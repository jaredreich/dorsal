import SwiftUI

struct ContentView: View {
    @Environment(MusicService.self) private var musicService
    @Environment(AccountStore.self) private var accounts
    @Environment(AppSession.self) private var session
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum Route: Hashable {
        case account(UUID?)
        case accountPicker
        case setup
    }

    private var route: Route {
        if musicService.isAuthenticated {
            return .account(musicService.activeAccount?.id)
        }
        return accounts.accounts.isEmpty ? .setup : .accountPicker
    }

    private var routeTransition: AnyTransition {
        reduceMotion ? .identity : .opacity
    }

    private var routeAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.25)
    }

    var body: some View {
        ZStack {
            if session.isChangingAccount {
                AccountTransitionView()
                    .transition(routeTransition)
            } else {
                Group {
                    if musicService.isAuthenticated {
                        MainTabView()
                    } else if !accounts.accounts.isEmpty {
                        NavigationStack {
                            AccountsView(mode: .picker)
                        }
                    } else {
                        ServerSetupView(mode: .firstAccount)
                    }
                }
                // The account is part of the route, so no navigation, search or
                // other view state carries over from the previous account.
                .id(route)
                .transition(routeTransition)
            }
        }
        .animation(routeAnimation, value: route)
    }
}

/// Covers the root while a session boundary resets its stores and loads the
/// next account's cached library.
private struct AccountTransitionView: View {
    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()

            ProgressView()
                .controlSize(.large)
                .accessibilityLabel(Text("accessibility.loading"))
        }
    }
}
