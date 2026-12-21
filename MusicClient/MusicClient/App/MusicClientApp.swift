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
            // Siri app selection arrives as NSUserActivity, not through the extension.
            .onContinueUserActivity(NSStringFromClass(INPlayMediaIntent.self)) { userActivity in
                guard let intent = userActivity.interaction?.intent as? INPlayMediaIntent else { return }
                let handler = environment.makePlayMediaHandler()
                handler.resolveMediaItems(for: intent) { _ in
                    handler.handle(intent: intent) { _ in }
                }
            }
    }
}
