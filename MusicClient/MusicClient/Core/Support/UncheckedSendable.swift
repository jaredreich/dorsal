import Foundation

/// Carries a value across a concurrency boundary that the compiler can't prove
/// safe. Use only for values whose cross-thread use is guaranteed by the API
/// that provides them, such as Intents completion handlers or the
/// AVAudioEngine node passed through SFBAudioEngine's graph callback.
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}
