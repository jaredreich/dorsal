import SwiftUI
import Intents

@main
struct MusicClientApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup {
            RootView(environment: appDelegate.environment)
        }
    }
}

/// Injects the app's services into the SwiftUI environment.
private struct RootView: View {
    let environment: AppEnvironment

    var body: some View {
        ContentView()
            .environment(environment.musicService)
            .environment(environment.session)
            .environment(environment.accounts)
            .environment(environment.settings)
            .environment(environment.library)
            .environment(environment.mediaStore)
            .environment(environment.artworkLoader)
            .environment(environment.downloader)
            .environment(environment.player)
            .environment(environment.equalizer)
            .environment(environment.networkMonitor)
            .environment(environment.themeManager)
            .environment(\.appAccentColor, environment.themeManager.accentColor)
            // Handle manual Siri app selection via NSUserActivity handoff.
            // When the user picks this app from Siri's app list, iOS delivers
            // the intent as a user activity instead of through the extension.
            .onContinueUserActivity(NSStringFromClass(INPlayMediaIntent.self)) { userActivity in
                guard let intent = userActivity.interaction?.intent as? INPlayMediaIntent else { return }
                let handler = environment.makePlayMediaHandler()
                handler.resolveMediaItems(for: intent) { _ in
                    handler.handle(intent: intent) { _ in }
                }
            }
    }
}
