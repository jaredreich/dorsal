import Foundation
import os

/// Use these instead of `print`. Interpolations stay private; mark public only
/// non-sensitive data, and never log full request URLs.
enum Log {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.jaredreich.music"

    static let app = Logger(subsystem: subsystem, category: "app")
    static let playback = Logger(subsystem: subsystem, category: "playback")
    static let session = Logger(subsystem: subsystem, category: "session")
    static let carplay = Logger(subsystem: subsystem, category: "carplay")
    static let network = Logger(subsystem: subsystem, category: "network")
    static let downloads = Logger(subsystem: subsystem, category: "downloads")
    static let library = Logger(subsystem: subsystem, category: "library")
    static let intents = Logger(subsystem: subsystem, category: "intents")

    static let playbackSignposter = OSSignposter(logger: playback)
}

extension URL {
    /// Scheme, host, port and path only; query and user info may contain secrets.
    var redactedForLogging: String {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else {
            return "<unparseable url>"
        }
        let hadQuery = components.query != nil
        components.query = nil
        components.fragment = nil
        components.user = nil
        components.password = nil
        let base = components.string ?? "<unparseable url>"
        return hadQuery ? base + "?<redacted>" : base
    }
}
