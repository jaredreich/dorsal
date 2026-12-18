import UIKit
import Intents

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Built when SwiftUI creates the delegate, before the first scene connects.
    let environment: AppEnvironment

    override init() {
        environment = AppEnvironment.bootstrap()
        super.init()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // The audio session category is configured by AudioSessionController
        // when the environment is built; it's activated only to play.
        let state = application.applicationState.rawValue
        let protectedData = application.isProtectedDataAvailable
        let signedIn = environment.musicService.isAuthenticated
        Log.app.notice("Launched (app state \(state), protected data: \(protectedData), signed in: \(signedIn))")
        requestSiriAuthorization()
        donateMediaPlaybackIntent()
        return true
    }

    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        if intent is INPlayMediaIntent {
            return environment.makePlayMediaHandler()
        }

        return nil
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if connectingSceneSession.role == .carTemplateApplication {
            let sceneConfig = UISceneConfiguration(name: "CarPlay", sessionRole: connectingSceneSession.role)
            sceneConfig.delegateClass = CarPlaySceneDelegate.self
            return sceneConfig
        } else {
            let sceneConfig = UISceneConfiguration(name: "Default", sessionRole: connectingSceneSession.role)
            return sceneConfig
        }
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        environment.downloader.backgroundSessionCompletionHandler = completionHandler
        environment.downloader.resumeBackgroundSession()
    }

    // MARK: - Siri

    /// Nonisolated: Intents calls the completion on a background queue.
    private nonisolated func requestSiriAuthorization() {
        INPreferences.requestSiriAuthorization { status in
            switch status {
            case .authorized:
                Log.intents.info("Siri authorization granted")
            case .denied:
                Log.intents.info("Siri authorization denied")
            case .restricted:
                Log.intents.info("Siri authorization restricted")
            case .notDetermined:
                Log.intents.info("Siri authorization not determined")
            @unknown default:
                Log.intents.info("Unknown Siri authorization status")
            }
        }
    }

    private func donateMediaPlaybackIntent() {
        let intent = INPlayMediaIntent()
        intent.suggestedInvocationPhrase = "Play music"

        let interaction = INInteraction(intent: intent, response: nil)
        interaction.donate { error in
            if let error = error {
                Log.intents.error("Failed to donate media playback intent: \(error.localizedDescription, privacy: .public)")
            } else {
                Log.intents.debug("Donated media playback intent")
            }
        }
    }
}
