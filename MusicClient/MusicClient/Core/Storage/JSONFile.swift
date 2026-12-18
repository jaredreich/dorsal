import Foundation
import os

/// Reads JSON files the app wrote itself, telling "missing" apart from
/// "unreadable" so a damaged file is set aside and rebuilt instead of
/// silently becoming empty data.
enum JSONFile {
    enum LoadResult<Value> {
        case missing
        case loaded(Value)
        /// The file exists but couldn't be read or decoded.
        case corrupt
    }

    static func load<Value: Decodable>(_ type: Value.Type, from url: URL) -> LoadResult<Value> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        do {
            let data = try Data(contentsOf: url)
            return .loaded(try JSONDecoder().decode(type, from: data))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // Removed between the check and the read.
            return .missing
        } catch {
            Log.library.error("Unreadable \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .corrupt
        }
    }

    /// Loads `url`; a damaged file is moved aside (to `<name>.corrupt`, kept
    /// for diagnosis, replacing any earlier one) and reported to `signal`.
    /// Without a signal the file is left alone and treated as missing, which
    /// is what read-only readers such as the Siri extension want.
    static func load<Value: Decodable>(_ type: Value.Type, from url: URL, corruptFiles signal: CorruptFileSignal?) -> Value? {
        switch load(type, from: url) {
        case .missing:
            return nil
        case .loaded(let value):
            return value
        case .corrupt:
            if let signal {
                quarantine(url)
                signal.report()
            }
            return nil
        }
    }

    static func quarantine(_ url: URL) {
        let destination = url.appendingPathExtension("corrupt")
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: destination)
        do {
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            // Can't move it: delete it so it isn't read again.
            try? fileManager.removeItem(at: url)
        }
    }
}

/// Tells the library that a stored file was damaged and needs rebuilding.
/// Reports made before anyone listens are delivered when the handler is set.
final class CorruptFileSignal: Sendable {
    private struct State {
        var handler: (@Sendable () -> Void)?
        var pending = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    func report() {
        let handler = state.withLock { state -> (@Sendable () -> Void)? in
            if state.handler == nil { state.pending = true }
            return state.handler
        }
        handler?()
    }

    /// Sets the handler; calls it at once if a report is already pending.
    func setHandler(_ handler: @escaping @Sendable () -> Void) {
        let deliverPending = state.withLock { state -> Bool in
            state.handler = handler
            defer { state.pending = false }
            return state.pending
        }
        if deliverPending { handler() }
    }
}
