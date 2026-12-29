import Foundation
import Observation
import os

@MainActor
protocol PlaybackMediaProviding: AnyObject {
    func cachedFileURL(for songID: String) -> URL?
    func isCached(songID: String) -> Bool
    func prepareForPlayback(_ song: Song) async throws -> URL
    func addToRecentlyPlayed(albumID: String)
    func songs(forAlbumID albumID: String) -> [Song]
}

@MainActor
@Observable
final class PlaybackCoordinator {
    private(set) var snapshot = PlaybackSnapshot()

    @ObservationIgnored let snapshots = ChangeBroadcaster<PlaybackSnapshot>()

    @ObservationIgnored private(set) var state = PlaybackState()

    @ObservationIgnored private let engine: any PlaybackEngine
    @ObservationIgnored private let session: any AudioSessionControlling
    @ObservationIgnored private let media: any PlaybackMediaProviding
    @ObservationIgnored private let nowPlaying: any NowPlayingPublishing
    @ObservationIgnored private let remoteCommands: any RemoteCommandHandling
    @ObservationIgnored private let persistence: any PlaybackPersisting
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let startRetryPolicy = StartRetryPolicy()

    @ObservationIgnored private var pendingEvents: [PlaybackEvent] = []
    @ObservationIgnored private var isProcessing = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var pendingLoadTask: Task<Void, Never>?
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var resolutionTask: Task<Void, Never>?
    @ObservationIgnored private var interruptionProbeTask: Task<Void, Never>?
    @ObservationIgnored private var listenerTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var signposts: [Int: (kind: SignpostKind, state: OSSignpostIntervalState)] = [:]

    private enum SignpostKind {
        case start, download, startAfterDownload

        func begin() -> OSSignpostIntervalState {
            let signposter = Log.playbackSignposter
            switch self {
            case .start: return signposter.beginInterval("Start", id: signposter.makeSignpostID())
            case .download: return signposter.beginInterval("Download", id: signposter.makeSignpostID())
            case .startAfterDownload: return signposter.beginInterval("Start After Download", id: signposter.makeSignpostID())
            }
        }

        func end(_ state: OSSignpostIntervalState) {
            let signposter = Log.playbackSignposter
            switch self {
            case .start: signposter.endInterval("Start", state)
            case .download: signposter.endInterval("Download", state)
            case .startAfterDownload: signposter.endInterval("Start After Download", state)
            }
        }
    }

    init(engine: any PlaybackEngine,
         session: any AudioSessionControlling,
         media: any PlaybackMediaProviding,
         nowPlaying: any NowPlayingPublishing,
         remoteCommands: any RemoteCommandHandling,
         persistence: any PlaybackPersisting,
         settings: AppSettings,
         lifecycleEvents: AsyncStream<AppLifecycleEvent>? = nil) {
        self.engine = engine
        self.session = session
        self.media = media
        self.nowPlaying = nowPlaying
        self.remoteCommands = remoteCommands
        self.persistence = persistence
        self.settings = settings

        remoteCommands.register { [weak self] command in
            self?.handleRemoteCommand(command) ?? false
        }
        remoteCommands.updateAvailability(snapshot)
        listen(engineEvents: engine.events, sessionEvents: session.events, lifecycleEvents: lifecycleEvents)
    }

    private func listen(engineEvents: AsyncStream<EngineEvent>,
                        sessionEvents: AsyncStream<AudioSessionEvent>,
                        lifecycleEvents: AsyncStream<AppLifecycleEvent>?) {
        listenerTasks.append(Task { [weak self] in
            for await event in engineEvents {
                guard let self else { return }
                switch event {
                case .renderingChanged: self.send(.engineRenderingChanged)
                case .configurationChanged: self.send(.engineConfigurationChanged)
                case .nowPlayingChanged(let songID): self.send(.engineNowPlayingChanged(songID: songID))
                case .endOfAudio: self.send(.engineEndOfAudio)
                }
            }
        })
        listenerTasks.append(Task { [weak self] in
            for await event in sessionEvents {
                guard let self else { return }
                switch event {
                case .interruptionBegan: self.send(.interruptionBegan)
                case .interruptionEnded(let shouldResume): self.send(.interruptionEnded(shouldResume: shouldResume))
                case .routeChanged(let oldDeviceUnavailable): self.send(.routeChanged(oldDeviceUnavailable: oldDeviceUnavailable))
                case .mediaServicesReset: self.send(.mediaServicesReset)
                }
            }
        })
        if let lifecycleEvents {
            listenerTasks.append(Task { [weak self] in
                for await event in lifecycleEvents {
                    guard let self else { return }
                    switch event {
                    case .didEnterBackground: self.send(.appDidEnterBackground)
                    case .didBecomeActive: self.send(.appDidBecomeActive)
                    }
                }
            })
        }
    }


    var currentSong: Song? { snapshot.currentSong }
    var isPlaying: Bool { snapshot.isPlaying }
    var isLoading: Bool { snapshot.isLoading }
    var duration: TimeInterval { snapshot.duration }
    var hasNext: Bool { snapshot.hasNext }

    var currentTime: TimeInterval {
        PlaybackReducer.livePosition(state, makeContext())
    }


    func play(queue songs: [Song], startIndex: Int = 0) {
        send(.playQueue(songs, startIndex: startIndex, intent: .play))
    }

    func resume() {
        send(.setIntent(.play))
    }

    func pause() {
        send(.setIntent(.pause))
    }

    func togglePlayPause() {
        send(.togglePlayPause)
    }

    func playNext() {
        send(.next)
    }

    func playPrevious() {
        send(.previous)
    }

    func seek(to time: TimeInterval) {
        send(.seek(time))
    }

    func stop() {
        send(.stop)
    }

    func updateQueue(_ songs: [Song]) {
        send(.updateQueue(songs))
    }

    func restoreSavedPlayback() {
        guard state.currentSong == nil else { return }
        guard let saved = persistence.load() else {
            Log.playback.notice("Restore: nothing saved")
            return
        }
        let songs = media.songs(forAlbumID: saved.albumID).sortedByTrack()
        guard let index = songs.firstIndex(where: { $0.id == saved.songID }) else {
            Log.playback.notice("Restore: saved song not in the library (album songs: \(songs.count))")
            return
        }
        send(.restore(songs, index: index, position: saved.currentTime))
    }

    func carPlayConnected() {
        restoreSavedPlayback()
        send(.carPlayConnected)
    }

    func carPlayDisconnected() {
        send(.carPlayDisconnected)
    }

    func persistNow() {
        persist()
    }

    func resetForAccountChange() {
        persist()
        loadTask?.cancel()
        pendingLoadTask?.cancel()
        startTask?.cancel()
        interruptionProbeTask?.cancel()
        send(.reset)
    }

    private func handleRemoteCommand(_ command: RemoteCommand) -> Bool {
        Log.playback.notice("Remote command \(command.logName, privacy: .public), hasSong=\(self.state.currentSong != nil)")
        guard state.currentSong != nil else { return false }
        switch command {
        case .play: send(.setIntent(.play))
        case .pause: send(.setIntent(.pause))
        case .togglePlayPause: send(.togglePlayPause)
        case .next:
            guard state.queue.hasNext else { return false }
            send(.next)
        case .previous: send(.previous)
        case .seek(let time): send(.seek(time))
        }
        return true
    }


    func send(_ event: PlaybackEvent) {
        pendingEvents.append(event)
        guard !isProcessing else { return }
        isProcessing = true
        defer { isProcessing = false }
        while !pendingEvents.isEmpty {
            let next = pendingEvents.removeFirst()
            let context = makeContext()
            let effects = PlaybackReducer.reduce(&state, next, context)
            // Notice-level codes only; no song metadata.
            let names = effects.map(\.logName).joined(separator: ", ")
            Log.playback.notice("\(next.logName, privacy: .public) → [\(names, privacy: .public)] \(self.state.logSummary, privacy: .public) \(context.logSummary, privacy: .public)")
            for effect in effects {
                run(effect)
            }
        }
        // Publish once per batch; intermediate states never reach the screens.
        publishIfChanged()
    }

    private func makeContext() -> PlaybackContext {
        PlaybackContext(
            engine: PlaybackContext.Engine(
                currentTime: engine.currentTime,
                duration: engine.duration,
                isRendering: engine.isRendering,
                isLoaded: engine.isLoaded
            ),
            isCached: { [media] in media.isCached(songID: $0) },
            prefetchEnabled: settings.prefetchNextSong,
            isCarAudioRoute: session.isCarAudioRoute
        )
    }

    private func publishIfChanged() {
        let newSnapshot = PlaybackSnapshot(state)
        guard newSnapshot != snapshot else { return }
        snapshot = newSnapshot
        nowPlaying.update(newSnapshot, elapsed: currentTime)
        remoteCommands.updateAvailability(newSnapshot)
        snapshots.send(newSnapshot)
    }


    private func run(_ effect: PlaybackEffect) {
        switch effect {
        case .stopEngine:
            engine.stop()
        case .pauseEngine:
            engine.pause()
        case .resumeEngine:
            if !engine.resume() {
                Log.playback.error("Resuming the engine failed")
                send(.engineRenderingChanged)
            }
        case .seekEngine(let time):
            engine.seek(to: time)
        case .obtainFile(let song, let attempt):
            obtainFile(song, attempt: attempt)
        case .obtainPendingFile(let song, let attempt):
            obtainPendingFile(song, attempt: attempt)
        case .cancelPendingFile:
            pendingLoadTask?.cancel()
            pendingLoadTask = nil
        case .startEngine(let song, let url, let startAt, let thenPause, let attempt):
            startEngine(song: song, url: url, startAt: startAt, thenPause: thenPause, attempt: attempt)
        case .enqueueNext(let song):
            enqueue(song)
        case .clearEnqueued:
            engine.clearEnqueued()
        case .prefetch(let song):
            Task { [weak self, media] in
                do {
                    _ = try await media.prepareForPlayback(song)
                    self?.send(.prefetchCompleted(songID: song.id))
                } catch is CancellationError {
                } catch {
                    Log.playback.error("Prefetching \(song.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        case .activateSession:
            session.activate()
        case .deactivateSession:
            session.deactivate()
        case .reconfigureSession:
            session.configure()
        case .resolveInterruptionEnd(let shouldResume, let wantsPlayback, let token):
            resolutionTask?.cancel()
            interruptionProbeTask?.cancel()
            resolutionTask = Task { [weak self, session] in
                let allowed = await session.resolveInterruptionEnd(shouldResume: shouldResume, wantsPlayback: wantsPlayback)
                guard !Task.isCancelled else { return }
                self?.send(.interruptionResolved(token: token, resumeAllowed: allowed))
            }
        case .cancelInterruptionResolution:
            resolutionTask?.cancel()
            resolutionTask = nil
            interruptionProbeTask?.cancel()
            interruptionProbeTask = nil
        case .probeStaleInterruption(let token):
            interruptionProbeTask?.cancel()
            interruptionProbeTask = Task { [weak self, session] in
                let canRecover = await session.canRecoverStaleInterruption()
                guard !Task.isCancelled, canRecover else { return }
                self?.send(.interruptionRecovered(token: token))
            }
        case .addToRecentlyPlayed(let albumID):
            media.addToRecentlyPlayed(albumID: albumID)
        case .persist:
            persist()
        case .clearPersisted:
            persistence.clear()
        }
    }

    private func obtainFile(_ song: Song, attempt: Int) {
        loadTask?.cancel()
        endSignposts(exceptAttempt: attempt)
        if let url = media.cachedFileURL(for: song.id) {
            signposts[attempt] = (.start, SignpostKind.start.begin())
            send(.fileReady(attempt: attempt, url))
            return
        }
        signposts[attempt] = (.download, SignpostKind.download.begin())
        loadTask = Task { [weak self, media] in
            do {
                let url = try await media.prepareForPlayback(song)
                guard let self else { return }
                if let interval = self.signposts.removeValue(forKey: attempt) {
                    interval.kind.end(interval.state)
                    self.signposts[attempt] = (.startAfterDownload, SignpostKind.startAfterDownload.begin())
                }
                self.send(.fileReady(attempt: attempt, url))
            } catch {
                if !(error is CancellationError) {
                    Log.playback.error("Getting \(song.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                }
                self?.send(.fileFailed(attempt: attempt))
            }
        }
    }

    private func obtainPendingFile(_ song: Song, attempt: Int) {
        pendingLoadTask?.cancel()
        pendingLoadTask = Task { [weak self, media] in
            do {
                let url = try await media.prepareForPlayback(song)
                guard !Task.isCancelled else { return }
                self?.send(.fileReady(attempt: attempt, url))
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                Log.playback.error("Getting \(song.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                self?.send(.fileFailed(attempt: attempt))
            }
        }
    }

    private func startEngine(song: Song, url: URL, startAt: TimeInterval?, thenPause: Bool, attempt: Int) {
        startTask?.cancel()
        // The first try runs now, so a cached song starts without a hop.
        switch tryStartEngine(song: song, url: url, startAt: startAt, thenPause: thenPause, attempt: attempt) {
        case .started, .abandoned:
            return
        case .retry:
            break
        }
        let policy = startRetryPolicy
        startTask = Task { [weak self] in
            for retry in 1..<policy.maximumTries {
                guard await policy.waitBefore(retry: retry), let self else { return }
                switch self.tryStartEngine(song: song, url: url, startAt: startAt, thenPause: thenPause, attempt: attempt) {
                case .started, .abandoned:
                    return
                case .retry:
                    continue
                }
            }
            self?.send(.engineStartFailed(attempt: attempt))
        }
    }

    private enum StartResult { case started, retry, abandoned }

    private func tryStartEngine(song: Song, url: URL, startAt: TimeInterval?, thenPause: Bool, attempt: Int) -> StartResult {
        guard state.attempt == attempt, state.phase.isLoading else { return .abandoned }
        guard state.interruption == .none else {
            send(.engineStartDeferred(attempt: attempt))
            return .abandoned
        }
        guard session.activate() else { return .retry }
        do {
            try engine.play(url: url, songID: song.id, startAt: startAt)
            if thenPause {
                engine.pause()
            }
            send(.engineStarted(attempt: attempt))
            if let interval = signposts.removeValue(forKey: attempt) {
                interval.kind.end(interval.state)
            }
            return .started
        } catch {
            Log.playback.error("Starting \(song.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            engine.stop()
            return .retry
        }
    }

    private func endSignposts(exceptAttempt attempt: Int) {
        for (key, interval) in signposts where key != attempt {
            interval.kind.end(interval.state)
            signposts[key] = nil
        }
    }

    private func enqueue(_ song: Song) {
        guard let url = media.cachedFileURL(for: song.id) else {
            send(.enqueueFailed(songID: song.id))
            return
        }
        do {
            try engine.enqueue(url: url, songID: song.id)
        } catch {
            Log.playback.error("Enqueueing \(song.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            send(.enqueueFailed(songID: song.id))
        }
    }

    /// Saves current song and position; only explicit stop clears them.
    private func persist() {
        guard let song = state.currentSong else { return }
        persistence.save(SavedPlaybackState(
            albumID: song.albumID,
            songID: song.id,
            currentTime: currentTime
        ))
    }
}

extension LibraryStore: PlaybackMediaProviding {
    func cachedFileURL(for songID: String) -> URL? {
        mediaStore.cachedFileURL(for: songID)
    }
}

extension PlaybackState {
    var logSummary: String {
        let phaseName: String
        switch phase {
        case .idle: phaseName = "idle"
        case .loading(let attempt, let needsDownload): phaseName = "loading(\(attempt)\(needsDownload ? ",download" : ""))"
        case .ready: phaseName = "ready"
        case .playing: phaseName = "playing"
        case .failed: phaseName = "failed"
        }
        let interruptionName: String
        switch interruption {
        case .none: interruptionName = "none"
        case .active: interruptionName = "active"
        case .resolving(let token): interruptionName = "resolving(\(token))"
        }
        let queuePosition = currentSong == nil ? "-" : "\(queue.index + 1)/\(queue.songs.count)"
        return "phase=\(phaseName) intent=\(intent) loaded=\(isEngineLoaded) warm=\(keepsEngineWarm) interruption=\(interruptionName) queue=\(queuePosition) pos=\(Int(position)) pending=\(pendingSelection != nil) selection=\(selectionID)"
    }
}

extension PlaybackContext {
    var logSummary: String {
        "engine(rendering=\(engine.isRendering) loaded=\(engine.isLoaded)) car=\(isCarAudioRoute)"
    }
}

extension RemoteCommand {
    var logName: String { String(String(describing: self).prefix { $0 != "(" }) }
}

// Case names only; payloads can contain song metadata.
extension PlaybackEvent {
    var logName: String { String(String(describing: self).prefix { $0 != "(" }) }
}

extension PlaybackEffect {
    var logName: String { String(String(describing: self).prefix { $0 != "(" }) }
}
