//  Routes Siri intents to appropriate handlers

import Intents

final class IntentHandler: INExtension {
    // Loaded once per extension process and reused across requests.
    private let libraryIndex = LibraryIndex()

    override func handler(for intent: INIntent) -> Any {
        if intent is INPlayMediaIntent {
            return PlayMediaIntentHandler(libraryIndex: libraryIndex)
        }

        return self
    }
}
