import Foundation
import os

/// Structured logging categories for the app and its extensions.
///
/// Use these instead of `print`. Interpolated values are private by default in
/// release logs; mark identifiers `privacy: .public` only when they carry no
/// user or credential data. Never log a full request URL: some sources put
/// credentials in the query string, so use `URL.redactedForLogging`.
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

    /// Intervals for the playback latency targets, viewable in Instruments
    /// (os_signpost): "Start" (request to first audio, cached), "Download"
    /// (request to file ready) and "Start After Download" (file ready to first
    /// audio).
    static let playbackSignposter = OSSignposter(logger: playback)
}

extension URL {
    /// Scheme, host, port and path only. Query items, fragments and user info are
    /// dropped because they can carry tokens, salts or API keys.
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
