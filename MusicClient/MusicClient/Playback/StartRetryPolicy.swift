import Foundation

struct StartRetryPolicy: Sendable {
    var maximumTries = 5
    var baseDelay: Duration = .milliseconds(120)

    func waitBefore(retry: Int) async -> Bool {
        do {
            try await Task.sleep(for: baseDelay * retry)
            return true
        } catch {
            return false
        }
    }
}
