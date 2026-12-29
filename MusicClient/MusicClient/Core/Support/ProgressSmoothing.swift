import Foundation

@MainActor
enum ProgressSmoothing {
    static let pollInterval: Duration = .milliseconds(100)
    static let minimumDisplayDuration: TimeInterval = 1.0
    static let completionAnimationDuration: TimeInterval = 0.2
    static let completionHold: Duration = .milliseconds(300)
    static let maximumIncompleteProgress = 0.95

    static func displayedProgress(elapsed: TimeInterval, actual: Double) -> Double {
        // Ease toward completion without reaching it until the operation actually finishes.
        let easedProgress = min(maximumIncompleteProgress, elapsed / (elapsed + 1.0))
        return max(easedProgress, min(actual, maximumIncompleteProgress))
    }

    static func startUpdates(
        actualProgress: @escaping @MainActor () -> Double,
        isCurrent: @escaping @MainActor () -> Bool = { true },
        setProgress: @escaping @MainActor (Double) -> Void
    ) -> Task<Void, Never> {
        let start = Date()
        return Task { @MainActor in
            while !Task.isCancelled, isCurrent() {
                let elapsed = Date().timeIntervalSince(start)
                setProgress(displayedProgress(elapsed: elapsed, actual: actualProgress()))
                try? await Task.sleep(for: pollInterval)
            }
        }
    }

    static func waitForMinimumDisplay(since start: Date) async throws {
        let remaining = minimumDisplayDuration - Date().timeIntervalSince(start)
        if remaining > 0 {
            try await Task.sleep(for: .seconds(remaining))
        }
    }
}
