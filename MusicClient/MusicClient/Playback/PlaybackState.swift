import Foundation

/// What the user wants. Changes only on an explicit command (app, remote, Siri)
/// or when the system decides for them (another app took audio, headphones
/// unplugged). Survives interruptions.
enum PlaybackIntent: Equatable, Sendable {
    case play
    case pause
}

/// What is actually happening, without the per-stage details (see
/// `PlaybackStage`). Derived; used by the snapshot, logs and tests.
enum PlaybackPhase: Equatable, Sendable {
    /// No song.
    case idle
    /// Getting the song's file (downloading if `needsDownload`) and starting
    /// the engine. `attempt` identifies this load; results from older attempts
    /// are ignored.
    case loading(attempt: Int, needsDownload: Bool)
    /// A song is current but not rendering. The engine may hold its decoder
    /// (`PlaybackState.isEngineLoaded`) or not.
    case ready
    /// Rendering audio.
    case playing
    /// The last load failed. The song stays current; playing retries.
    case failed

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

/// A system audio interruption (call, alarm, Siri, another app).
enum InterruptionStatus: Equatable, Sendable {
    case none
    /// The system owns the audio hardware.
    case active
    /// The interruption ended; waiting for the session policy to decide
    /// whether to resume (identified by `token`).
    case resolving(token: Int)
}

/// What the engine holds while a song is current but not rendering.
enum EngineHold: Equatable, Sendable {
    /// Nothing; starting means loading the song again.
    case unloaded
    /// The current song's decoder, paused.
    /// - `warm`: kept loaded on purpose so the app stays the system's Now
    ///   Playing app (CarPlay is connected).
    /// - `gapless`: what was prepared for the next song before it stopped.
    case loaded(warm: Bool, gapless: GaplessState)
}

/// Gapless preparation for the song after the current one.
struct GaplessState: Equatable, Sendable {
    /// The next song, enqueued in the engine for a gapless transition.
    var enqueuedNextSongID: String?
    /// The current song for which the next song was already prefetched or
    /// enqueued (so it happens once per song).
    var prefetchedForSongID: String?
}

/// A load in progress: the song's file is being obtained, then the engine
/// started.
struct LoadingState: Equatable, Sendable {
    /// Identifies this load; results from older attempts are ignored.
    var attempt: Int
    /// The file is being downloaded (shown as loading).
    var needsDownload: Bool
    /// Where the engine starts (seconds); nil from the beginning.
    var startAt: TimeInterval?
    /// End paused with the engine kept loaded (CarPlay connected).
    var warm: Bool
}

/// Where playback is. Each stage carries only the data that's valid in it, so
/// combinations like "loading with a gapless song enqueued" or "warm but
/// unloaded" can't be represented.
enum PlaybackStage: Equatable, Sendable {
    /// No song.
    case idle
    case loading(LoadingState)
    /// A song is current but not rendering.
    case ready(EngineHold)
    /// Rendering audio.
    case playing(GaplessState)
    /// The last load failed. The song stays current; playing retries.
    case failed
}

struct PlaybackState: Equatable, Sendable {
    var queue = PlaybackQueue()
    var intent: PlaybackIntent = .pause
    var stage: PlaybackStage = .idle
    var interruption: InterruptionStatus = .none
    /// Whether a CarPlay scene is connected; pauses are kept warm for its Now
    /// Playing template.
    var isCarPlayConnected = false

    /// Position captured at the last transition (seconds). While the engine
    /// holds the song, the engine is the source of truth.
    var position: TimeInterval = 0
    var duration: TimeInterval = 0

    /// Incremented for every load; stale results carry an older value.
    var attempt = 0
    var interruptionToken = 0

    /// A song chosen while another is playing, waiting for its download. The
    /// current song keeps playing (and stays current everywhere) until the
    /// file is ready; then the selection becomes the queue in one step.
    var pendingSelection: PendingSelection?
    /// Identifies the user's latest song selection, across the download and
    /// the start that follow it. Changes when a different song is selected
    /// (tap, next, previous, end of song, stop), not when a pending selection
    /// is applied. CarPlay uses it to tell when its request is finished.
    var selectionID = 0

    var currentSong: Song? { queue.currentSong }

    // MARK: Derived (read-only views of `stage`)

    var phase: PlaybackPhase {
        switch stage {
        case .idle: return .idle
        case .loading(let loading): return .loading(attempt: loading.attempt, needsDownload: loading.needsDownload)
        case .ready: return .ready
        case .playing: return .playing
        case .failed: return .failed
        }
    }

    /// The engine holds the current song's decoder (playing or paused).
    var isEngineLoaded: Bool {
        switch stage {
        case .playing, .ready(.loaded): return true
        case .idle, .loading, .ready(.unloaded), .failed: return false
        }
    }

    /// A load in progress, if any.
    var loading: LoadingState? {
        if case .loading(let loading) = stage { return loading }
        return nil
    }

    /// The engine is (or will end up) loaded and paused on purpose.
    var keepsEngineWarm: Bool {
        switch stage {
        case .loading(let loading): return loading.warm
        case .ready(.loaded(let warm, _)): return warm
        case .idle, .ready(.unloaded), .playing, .failed: return false
        }
    }

    var gapless: GaplessState? {
        switch stage {
        case .playing(let gapless), .ready(.loaded(_, let gapless)): return gapless
        case .idle, .loading, .ready(.unloaded), .failed: return nil
        }
    }

    var enqueuedNextSongID: String? { gapless?.enqueuedNextSongID }
}

struct PendingSelection: Equatable, Sendable {
    var songs: [Song]
    var startIndex: Int
    /// The download's attempt; its `fileReady` / `fileFailed` applies this.
    var attempt: Int

    var song: Song { songs[startIndex] }
}

/// Inputs to the playback reducer.
enum PlaybackEvent: Equatable, Sendable {
    // Commands
    case playQueue([Song], startIndex: Int, intent: PlaybackIntent)
    case setIntent(PlaybackIntent)
    case togglePlayPause
    case next
    case previous
    case seek(TimeInterval)
    case stop
    /// Like `stop`, but keeps the saved position (the account is changing and
    /// each account keeps its own).
    case reset
    case updateQueue([Song])
    /// Make a saved song current (paused) without touching the audio session.
    case restore([Song], index: Int, position: TimeInterval)
    case carPlayConnected
    /// CarPlay disconnected: the engine no longer needs to stay warm.
    case carPlayDisconnected

    // Effect results
    /// Also reports the download of a pending selection (its own attempt).
    case fileReady(attempt: Int, URL)
    case fileFailed(attempt: Int)
    case engineStarted(attempt: Int)
    case engineStartFailed(attempt: Int)
    /// The engine couldn't start because an interruption began meanwhile.
    case engineStartDeferred(attempt: Int)
    case enqueueFailed(songID: String)
    case prefetchCompleted(songID: String)

    // Engine
    case engineRenderingChanged
    case engineConfigurationChanged
    case engineNowPlayingChanged(songID: String?)
    case engineEndOfAudio

    // Audio session
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case interruptionResolved(token: Int, resumeAllowed: Bool)
    /// A probe found the previous interruption is no longer in effect even
    /// though its ended notification was never delivered.
    case interruptionRecovered(token: Int)
    case routeChanged(oldDeviceUnavailable: Bool)
    case mediaServicesReset

    // App lifecycle
    case appDidEnterBackground
    case appDidBecomeActive
}

/// Work the coordinator performs for the reducer.
enum PlaybackEffect: Equatable, Sendable {
    case stopEngine
    case pauseEngine
    case resumeEngine
    case seekEngine(TimeInterval)
    /// Resolve the song's local file (downloading if needed), then report
    /// `fileReady` / `fileFailed` for `attempt`.
    case obtainFile(Song, attempt: Int)
    /// Download a pending selection's file without touching current playback,
    /// then report `fileReady` / `fileFailed` for `attempt`. Replaces any
    /// earlier pending download.
    case obtainPendingFile(Song, attempt: Int)
    /// Stop waiting for a pending selection's file.
    case cancelPendingFile
    /// Activate the session (bounded retries), open the file, seek, and
    /// optionally pause, then report `engineStarted` / `engineStartFailed`.
    case startEngine(Song, URL, startAt: TimeInterval?, thenPause: Bool, attempt: Int)
    case enqueueNext(Song)
    case clearEnqueued
    case prefetch(Song)
    case activateSession
    case deactivateSession
    case reconfigureSession
    case resolveInterruptionEnd(shouldResume: Bool, wantsPlayback: Bool, token: Int)
    case cancelInterruptionResolution
    /// Ask the system whether an active interruption is stale (its ended
    /// notification was missed while suspended) and audio can be taken again.
    case probeStaleInterruption(token: Int)
    case addToRecentlyPlayed(albumID: String)
    case persist
    case clearPersisted
}

/// Facts about the engine and environment, sampled just before an event is
/// reduced so the reducer stays a pure function.
struct PlaybackContext {
    struct Engine: Equatable {
        var currentTime: TimeInterval?
        var duration: TimeInterval?
        var isRendering = false
        /// The engine holds a decoder (playing or paused).
        var isLoaded = false
    }

    var engine = Engine()
    var isCached: (String) -> Bool = { _ in false }
    var prefetchEnabled = true
    var isCarAudioRoute = false
}

/// The playback state as every surface (views, Now Playing, CarPlay, remote
/// commands) sees it.
struct PlaybackSnapshot: Equatable, Sendable {
    var currentSong: Song?
    var queue: [Song] = []
    var currentIndex = 0
    var intent: PlaybackIntent = .pause
    var isPlaying = false
    /// Waiting on a download for the current song.
    var isLoading = false
    /// The current song is loaded or playing (not loading, not failed).
    var isPrepared = false
    var preparationFailed = false
    var isInterrupted = false
    /// Position captured at the last transition; use
    /// `PlaybackCoordinator.currentTime` for the live value.
    var position: TimeInterval = 0
    var duration: TimeInterval = 0
    var hasNext = false
    var hasPrevious = false
    /// A load attempt identifier; changes whenever a new load starts.
    var attempt = 0
    /// The latest selection (see `PlaybackState.selectionID`).
    var selectionID = 0
    /// A selected song waiting for its download while the current one plays.
    var pendingSong: Song?

    init() {}

    init(_ state: PlaybackState) {
        currentSong = state.currentSong
        queue = state.queue.songs
        currentIndex = state.queue.index
        intent = state.intent
        isPlaying = state.phase == .playing
        if case .loading(_, let needsDownload) = state.phase {
            isLoading = needsDownload
        }
        isPrepared = state.phase == .playing || (state.phase == .ready && state.currentSong != nil)
        preparationFailed = state.phase == .failed
        isInterrupted = state.interruption != .none
        position = state.position
        duration = state.duration
        hasNext = state.queue.hasNext
        hasPrevious = state.queue.hasPrevious
        attempt = state.attempt
        selectionID = state.selectionID
        pendingSong = state.pendingSelection?.song
    }
}
