import Foundation

/// Fans one sequence of values out to any number of async-stream subscribers.
///
/// This is how non-view code (CarPlay, managers) observes app state: call
/// `stream()` and iterate it in a task you cancel when done. Views observe
/// state directly through SwiftUI instead.
@MainActor
final class ChangeBroadcaster<Element: Sendable> {
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]

    init() {}

    /// A new stream that receives every value sent after this call.
    func stream() -> AsyncStream<Element> {
        let (stream, continuation) = AsyncStream<Element>.makeStream()
        let id = UUID()
        continuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in
                self?.continuations[id] = nil
            }
        }
        return stream
    }

    func send(_ value: Element) {
        for continuation in continuations.values {
            continuation.yield(value)
        }
    }

    var subscriberCount: Int { continuations.count }
}
