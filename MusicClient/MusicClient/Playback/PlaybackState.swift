import Foundation

enum PlaybackIntent: Equatable, Sendable {
    case play
    case pause
}

enum PlaybackPhase: Equatable, Sendable {
    case idle
    case loading(attempt: Int, needsDownload: Bool)
    case ready
    case playing
    case failed

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }
}

enum InterruptionStatus: Equatable, Sendable {
    case none
    case active
    case resolving(token: Int)
}

enum EngineHold: Equatable, Sendable {
    case unloaded
    case loaded(warm: Bool, gapless: GaplessState)
}

struct GaplessState: Equatable, Sendable {
    var enqueuedNextSongID: String?
    var prefetchedForSongID: String?
}

struct LoadingState: Equatable, Sendable {
    var attempt: Int
    var needsDownload: Bool
    var startAt: TimeInterval?
    var warm: Bool
}

enum PlaybackStage: Equatable, Sendable {
    case idle
    case loading(LoadingState)
    case ready(EngineHold)
    case playing(GaplessState)
    case failed
}

struct PlaybackState: Equatable, Sendable {
    var queue = PlaybackQueue()
    var intent: PlaybackIntent = .pause
    var stage: PlaybackStage = .idle
    var interruption: InterruptionStatus = .none
    /// Whether CarPlay is connected; pauses stay warm for its Now Playing template.
    var isCarPlayConnected = false

    var position: TimeInterval = 0
    var duration: TimeInterval = 0

    var attempt = 0
    var interruptionToken = 0

    /// Newly chosen song waiting for download while the current song keeps playing.
    var pendingSelection: PendingSelection?
    /// Latest user selection; CarPlay correlates requests across download and start.
    var selectionID = 0

    var currentSong: Song? { queue.currentSong }


    var phase: PlaybackPhase {
        switch stage {
        case .idle: return .idle
        case .loading(let loading): return .loading(attempt: loading.attempt, needsDownload: loading.needsDownload)
        case .ready: return .ready
        case .playing: return .playing
        case .failed: return .failed
        }
    }

    var isEngineLoaded: Bool {
        switch stage {
        case .playing, .ready(.loaded): return true
        case .idle, .loading, .ready(.unloaded), .failed: return false
        }
    }

    var loading: LoadingState? {
        if case .loading(let loading) = stage { return loading }
        return nil
    }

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
    var attempt: Int

    var song: Song { songs[startIndex] }
}

enum PlaybackEvent: Equatable, Sendable {
    case playQueue([Song], startIndex: Int, intent: PlaybackIntent)
    case setIntent(PlaybackIntent)
    case togglePlayPause
    case next
    case previous
    case seek(TimeInterval)
    case stop
    case reset
    case updateQueue([Song])
    case restore([Song], index: Int, position: TimeInterval)
    case carPlayConnected
    case carPlayDisconnected

    case fileReady(attempt: Int, URL)
    case fileFailed(attempt: Int)
    case engineStarted(attempt: Int)
    case engineStartFailed(attempt: Int)
    case engineStartDeferred(attempt: Int)
    case enqueueFailed(songID: String)
    case prefetchCompleted(songID: String)

    case engineRenderingChanged
    case engineConfigurationChanged
    case engineNowPlayingChanged(songID: String?)
    case engineEndOfAudio

    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case interruptionResolved(token: Int, resumeAllowed: Bool)
    /// Probe found a missed interruption end is stale.
    case interruptionRecovered(token: Int)
    case routeChanged(oldDeviceUnavailable: Bool)
    case mediaServicesReset

    case appDidEnterBackground
    case appDidBecomeActive
}

enum PlaybackEffect: Equatable, Sendable {
    case stopEngine
    case pauseEngine
    case resumeEngine
    case seekEngine(TimeInterval)
    case obtainFile(Song, attempt: Int)
    case obtainPendingFile(Song, attempt: Int)
    case cancelPendingFile
    case startEngine(Song, URL, startAt: TimeInterval?, thenPause: Bool, attempt: Int)
    case enqueueNext(Song)
    case clearEnqueued
    case prefetch(Song)
    case activateSession
    case deactivateSession
    case reconfigureSession
    case resolveInterruptionEnd(shouldResume: Bool, wantsPlayback: Bool, token: Int)
    case cancelInterruptionResolution
    case probeStaleInterruption(token: Int)
    case addToRecentlyPlayed(albumID: String)
    case persist
    case clearPersisted
}

struct PlaybackContext {
    struct Engine: Equatable {
        var currentTime: TimeInterval?
        var duration: TimeInterval?
        var isRendering = false
        var isLoaded = false
    }

    var engine = Engine()
    var isCached: (String) -> Bool = { _ in false }
    var prefetchEnabled = true
    var isCarAudioRoute = false
}

struct PlaybackSnapshot: Equatable, Sendable {
    var currentSong: Song?
    var queue: [Song] = []
    var currentIndex = 0
    var intent: PlaybackIntent = .pause
    var isPlaying = false
    var isLoading = false
    var isPrepared = false
    var preparationFailed = false
    var isInterrupted = false
    var position: TimeInterval = 0
    var duration: TimeInterval = 0
    var hasNext = false
    var hasPrevious = false
    var attempt = 0
    var selectionID = 0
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
