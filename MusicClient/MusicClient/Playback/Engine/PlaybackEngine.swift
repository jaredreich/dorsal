import Foundation

enum EngineEvent: Equatable, Sendable {
    case renderingChanged
    case configurationChanged
    case nowPlayingChanged(songID: String?)
    case endOfAudio
}

@MainActor
protocol PlaybackEngine: AnyObject {
    var events: AsyncStream<EngineEvent> { get }

    /// Position and length of the loaded song; only meaningful while `isLoaded`.
    var currentTime: TimeInterval? { get }
    var duration: TimeInterval? { get }
    var isRendering: Bool { get }
    var isLoaded: Bool { get }

    func play(url: URL, songID: String, startAt: TimeInterval?) throws
    func enqueue(url: URL, songID: String) throws
    func clearEnqueued()
    func pause()
    func resume() -> Bool
    func stop()
    @discardableResult
    func seek(to time: TimeInterval) -> Bool
}
