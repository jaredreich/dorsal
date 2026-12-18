import Foundation

/// What the engine reports. Delivered in order through `PlaybackEngine.events`.
enum EngineEvent: Equatable, Sendable {
    /// Started or stopped rendering.
    case renderingChanged
    /// The output configuration changed (route, sample rate); the engine may
    /// have restarted itself.
    case configurationChanged
    /// The decoder now rendering changed, identified by song ID.
    case nowPlayingChanged(songID: String?)
    /// Every enqueued song finished.
    case endOfAudio
}

/// The audio engine as the playback coordinator sees it. Plays local files
/// only, identified by song ID.
@MainActor
protocol PlaybackEngine: AnyObject {
    var events: AsyncStream<EngineEvent> { get }

    /// Position and length of the loaded song. Only meaningful while
    /// `isLoaded`; after `stop()` they may still report the last song.
    var currentTime: TimeInterval? { get }
    var duration: TimeInterval? { get }
    var isRendering: Bool { get }
    /// Holds a decoder (playing or paused).
    var isLoaded: Bool { get }

    /// Replaces whatever is loaded with `url` and starts rendering, from
    /// `startAt` seconds when given (positioned before rendering starts, so
    /// there's no audible jump).
    func play(url: URL, songID: String, startAt: TimeInterval?) throws
    /// Queues `url` to start when the current song ends, gaplessly when the
    /// formats allow.
    func enqueue(url: URL, songID: String) throws
    func clearEnqueued()
    func pause()
    /// Resumes a paused engine in place. Returns false if it couldn't.
    func resume() -> Bool
    /// Stops rendering and unloads everything.
    func stop()
    @discardableResult
    func seek(to time: TimeInterval) -> Bool
}
