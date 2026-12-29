import Foundation
import os

enum JSONFile {
    enum LoadResult<Value> {
        case missing
        case loaded(Value)
        case corrupt
    }

    static func load<Value: Decodable>(_ type: Value.Type, from url: URL) -> LoadResult<Value> {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        do {
            let data = try Data(contentsOf: url)
            return .loaded(try JSONDecoder().decode(type, from: data))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            Log.library.error("Unreadable \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return .corrupt
        }
    }

    /// Loads a file, setting aside damaged ones for diagnosis unless `signal` is nil.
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
        do {
            try fileManager.removeItem(at: destination)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
        } catch {
            Log.library.error("Removing old quarantine file failed: \(error.localizedDescription, privacy: .public)")
        }
        do {
            try fileManager.moveItem(at: url, to: destination)
        } catch {
            Log.library.error("Quarantining \(url.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            do {
                try fileManager.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
            } catch {
                Log.library.error("Removing unreadable \(url.lastPathComponent, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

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

    func setHandler(_ handler: @escaping @Sendable () -> Void) {
        let deliverPending = state.withLock { state -> Bool in
            state.handler = handler
            defer { state.pending = false }
            return state.pending
        }
        if deliverPending { handler() }
    }
}
