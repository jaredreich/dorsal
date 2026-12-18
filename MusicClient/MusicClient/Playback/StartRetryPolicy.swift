import Foundation

/// How starting playback retries transient failures (the audio session
/// refusing to activate, or the decoder failing to open).
///
/// Five tries in total; before try n (n ≥ 2) it waits 120 ms × (n − 1), so the
/// whole sequence gives up after about 1.2 s. The caller stops early as soon
/// as a newer load supersedes the one being started.
struct StartRetryPolicy: Sendable {
    var maximumTries = 5
    var baseDelay: Duration = .milliseconds(120)

    /// Waits before retry number `retry` (1-based). Returns false if cancelled.
    func waitBefore(retry: Int) async -> Bool {
        do {
            try await Task.sleep(for: baseDelay * retry)
            return true
        } catch {
            return false
        }
    }
}
