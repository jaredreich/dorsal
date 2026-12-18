// Handles INPlayMediaIntent from Siri

import Intents

final class PlayMediaIntentHandler: NSObject, INPlayMediaIntentHandling {
    private let libraryIndex: LibraryIndex

    init(libraryIndex: LibraryIndex) {
        self.libraryIndex = libraryIndex
        super.init()
    }

    func confirm(intent: INPlayMediaIntent, completion: @escaping (INPlayMediaIntentResponse) -> Void) {
        completion(INPlayMediaIntentResponse(code: .ready, userActivity: nil))
    }

    func handle(intent: INPlayMediaIntent, completion: @escaping (INPlayMediaIntentResponse) -> Void) {
        let response = INPlayMediaIntentResponse(code: .continueInApp, userActivity: nil)
        completion(response)
    }

    func resolveMediaItems(
        for intent: INPlayMediaIntent,
        with completion: @escaping ([INPlayMediaMediaItemResolutionResult]) -> Void
    ) {
        guard let mediaSearch = intent.mediaSearch else {
            completion([INPlayMediaMediaItemResolutionResult.unsupported()])
            return
        }

        // The extension can outlive an account switch in the app.
        libraryIndex.useStorageDirectory(SharedStorage.activeAccountRoot())
        completion(SiriMediaResolver(index: libraryIndex).resolve(mediaSearch))
    }
}
