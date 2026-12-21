import Foundation

/// All playback decisions. A pure function of the current state, an event and
/// facts sampled from the engine, returning the work to do.
///
/// Rules worth knowing:
/// - Results carry the load `attempt` that requested them; anything from an
///   older attempt is ignored. That's what makes superseded loads, late
///   downloads and interrupted starts harmless.
/// - The engine is only started for a paused song when it must stay warm
///   (CarPlay). Otherwise a paused song stays unloaded, so preparing it never
///   activates the audio session or interrupts other apps.
/// - A warm engine stays loaded until CarPlay disconnects or the user plays or
///   pauses: app lifecycle events and engine reconfiguration don't unload it,
///   because CarPlay shows Now Playing only for the app holding audio.
/// - Pausing stops the engine rather than leaving it paused: a paused
///   AVAudioEngine still makes iOS treat the app as playing. The session stays
///   active so Now Playing and remote commands stay with this app.
/// - Any rendering the reducer didn't ask for (SFBAudioEngine restarts its
///   engine after interruptions and configuration changes) is stopped.
/// - Choosing a song that must be downloaded while another plays keeps the
///   current song playing until the file is ready (`pendingSelection`).
enum PlaybackReducer {
    typealias Effects = [PlaybackEffect]

    static func reduce(_ state: inout PlaybackState, _ event: PlaybackEvent, _ context: PlaybackContext) -> Effects {
        switch event {
        case .playQueue(let songs, let startIndex, let intent):
            return playQueue(&state, songs, startIndex: startIndex, intent: intent, context)

        case .setIntent(.play):
            return play(&state, context)

        case .setIntent(.pause):
            return pause(&state, context)

        case .togglePlayPause:
            if state.interruption != .none {
                // Nothing is rendering while interrupted, so every surface shows
                // the play control. Pressing it requests playback; an explicit
                // pause is still available as `setIntent(.pause)`.
                return play(&state, context)
            }
            let isPlayingOrStarting: Bool
            switch state.stage {
            case .playing: isPlayingOrStarting = true
            case .loading: isPlayingOrStarting = state.intent == .play
            case .idle, .ready, .failed: isPlayingOrStarting = false
            }
            return isPlayingOrStarting ? pause(&state, context) : play(&state, context)

        case .next:
            guard state.queue.hasNext else { return [] }
            return chooseQueueIndex(&state, state.queue.index + 1, context)

        case .previous:
            // Within the first two seconds, go to the previous song; otherwise
            // restart this one.
            if livePosition(state, context) < 2, state.queue.hasPrevious {
                return chooseQueueIndex(&state, state.queue.index - 1, context)
            }
            return seek(&state, to: 0, context)

        case .seek(let time):
            return seek(&state, to: time, context)

        case .stop, .reset:
            var effects = cancelPendingSelection(&state)
            state.selectionID += 1
            state.attempt += 1
            state.queue.clear()
            state.intent = .pause
            state.stage = .idle
            state.interruption = .none
            state.position = 0
            state.duration = 0
            effects += [.cancelInterruptionResolution, .stopEngine]
            if event == .stop {
                effects.append(.clearPersisted)
            }
            if !context.isCarAudioRoute {
                effects.append(.deactivateSession)
            }
            return effects

        case .updateQueue(let songs):
            return updateQueue(&state, songs, context)

        case .restore(let songs, let index, let position):
            guard state.currentSong == nil, songs.indices.contains(index) else { return [] }
            state.queue.set(songs, startIndex: index)
            state.intent = .pause
            state.stage = .ready(.unloaded)
            state.position = max(0, position)
            state.duration = songs[index].duration ?? 0
            return []

        case .carPlayConnected:
            return carPlayConnected(&state, context)

        case .carPlayDisconnected:
            return carPlayDisconnected(&state, context)

        case .fileReady(let attempt, let url):
            if let pending = state.pendingSelection, pending.attempt == attempt {
                return applyPendingSelection(&state, context)
            }
            guard let loading = state.loading, loading.attempt == attempt, let song = state.currentSong else { return [] }
            if state.interruption != .none || (state.intent == .pause && !loading.warm) {
                // Nothing to start yet; the song is current and ready to play.
                state.stage = .ready(.unloaded)
                state.position = loading.startAt ?? 0
                return [.persist]
            }
            return [.startEngine(song, url, startAt: loading.startAt, thenPause: state.intent == .pause, attempt: attempt)]

        case .fileFailed(let attempt), .engineStartFailed(let attempt):
            if let pending = state.pendingSelection, pending.attempt == attempt {
                // The selection still becomes current, showing the failure
                // (playing it retries), as if it had been chosen directly.
                state.pendingSelection = nil
                state.queue.set(pending.songs, startIndex: pending.startIndex)
                state.attempt += 1
                state.stage = .failed
                state.intent = .pause
                state.position = 0
                state.duration = pending.song.duration ?? 0
                return [.stopEngine, .persist]
            }
            guard let loading = state.loading, loading.attempt == attempt else { return [] }
            state.stage = .failed
            state.intent = .pause
            return [.stopEngine]

        case .engineStartDeferred(let attempt):
            guard let loading = state.loading, loading.attempt == attempt else { return [] }
            state.stage = .ready(.unloaded)
            state.position = loading.startAt ?? 0
            return [.persist]

        case .engineStarted(let attempt):
            return engineStarted(&state, attempt: attempt, context)

        case .enqueueFailed(let songID):
            updateGapless(&state) { gapless in
                if gapless.enqueuedNextSongID == songID {
                    gapless.enqueuedNextSongID = nil
                }
            }
            return []

        case .prefetchCompleted(let songID):
            guard case .playing(var gapless) = state.stage,
                  gapless.enqueuedNextSongID == nil,
                  let next = state.queue.peekNext(), next.id == songID else { return [] }
            gapless.enqueuedNextSongID = songID
            state.stage = .playing(gapless)
            return [.enqueueNext(next)]

        case .engineRenderingChanged:
            return engineRenderingChanged(&state, context)

        case .engineConfigurationChanged:
            return engineConfigurationChanged(&state, context)

        case .engineNowPlayingChanged(let songID):
            return gaplessAdvance(&state, to: songID, context)

        case .engineEndOfAudio:
            guard state.interruption == .none, state.loading == nil, state.currentSong != nil else { return [] }
            state.stage = .ready(.unloaded)
            if state.pendingSelection != nil {
                // The current song ended before the selection's download: move
                // to the selection now and wait for it there.
                return applyPendingSelection(&state, context)
            }
            if state.queue.next() != nil {
                return startLoading(&state, intent: state.intent, startAt: nil, context)
            }
            // End of the queue: stop on the first song, paused.
            state.queue.jump(to: 0)
            return startLoading(&state, intent: .pause, startAt: nil, context)

        case .interruptionBegan:
            if state.interruption == .none, state.isEngineLoaded,
               let time = context.engine.currentTime, time.isFinite, time > 0 {
                state.position = time
            }
            state.interruptionToken += 1
            state.interruption = .active
            // Clear the decoder now so a system auto-resume can't render stale audio.
            unloadIfHeld(&state)
            return [.cancelInterruptionResolution, .stopEngine, .persist]

        case .interruptionEnded(let shouldResume):
            guard state.interruption == .active else { return [] }
            state.interruption = .resolving(token: state.interruptionToken)
            return [
                .stopEngine,
                .persist,
                .resolveInterruptionEnd(shouldResume: shouldResume, wantsPlayback: state.intent == .play, token: state.interruptionToken),
            ]

        case .interruptionRecovered(let token):
            guard state.interruption == .active, token == state.interruptionToken else { return [] }
            state.interruption = .none
            var effects: Effects = [.stopEngine, .persist]
            if state.intent == .play, state.currentSong != nil, state.loading == nil {
                effects += startLoading(&state, intent: .play, startAt: resumePosition(state), context, keepsSelection: true)
            } else if state.isCarPlayConnected, state.currentSong != nil, state.loading == nil {
                effects += startLoading(&state, intent: .pause, startAt: resumePosition(state), context,
                                        keepsSelection: true, warm: true)
            }
            return effects

        case .interruptionResolved(let token, let resumeAllowed):
            guard case .resolving(let current) = state.interruption, current == token else { return [] }
            state.interruption = .none
            if state.intent == .play && !resumeAllowed {
                // Another app is playing; don't take the audio back.
                state.intent = .pause
            }
            var effects: Effects = [.stopEngine, .persist]
            if state.intent == .play, state.currentSong != nil, state.loading == nil {
                effects += startLoading(&state, intent: .play, startAt: resumePosition(state), context, keepsSelection: true)
            }
            return effects

        case .routeChanged(let oldDeviceUnavailable):
            if state.interruption != .none {
                if context.engine.isLoaded {
                    unloadIfHeld(&state)
                    return [.stopEngine]
                }
                return []
            }
            if context.isCarAudioRoute {
                return [.activateSession]
            }
            if oldDeviceUnavailable && state.intent == .play {
                // Headphones unplugged or the car disconnected: pause, like
                // the system apps do.
                return pause(&state, context)
            }
            return suspendIfPaused(&state, context)

        case .mediaServicesReset:
            var effects: Effects = [.cancelInterruptionResolution]
            if case .resolving = state.interruption {
                state.interruption = .none
            }
            guard state.interruption == .none else { return effects }
            if state.isEngineLoaded, let time = context.engine.currentTime, time.isFinite, time > 0 {
                state.position = time
            }
            unloadIfHeld(&state)
            effects += [.stopEngine, .reconfigureSession, .persist]
            if state.intent == .play, state.currentSong != nil, state.loading == nil {
                effects += startLoading(&state, intent: .play, startAt: resumePosition(state), context, keepsSelection: true)
            }
            return effects

        case .appDidEnterBackground, .appDidBecomeActive:
            var effects: Effects = []
            var reconciledStalePlaying = false
            if case .playing = state.stage {
                if let time = context.engine.currentTime, time.isFinite {
                    state.position = time
                }
                if !context.engine.isRendering {
                    // The engine stopped while the process was suspended and
                    // the event was missed; don't keep claiming to play.
                    state.stage = .ready(.unloaded)
                    reconciledStalePlaying = true
                }
            }
            if reconciledStalePlaying {
                if context.engine.isLoaded {
                    effects.append(.stopEngine)
                }
            } else {
                effects += suspendIfPaused(&state, context)
            }
            if event == .appDidEnterBackground {
                effects.append(.persist)
            }
            return effects
        }
    }

    // MARK: - Commands

    private static func playQueue(_ state: inout PlaybackState, _ songs: [Song], startIndex: Int,
                                  intent: PlaybackIntent, _ context: PlaybackContext) -> Effects {
        guard songs.indices.contains(startIndex) else { return [] }
        var effects = cancelPendingSelection(&state)
        state.selectionID += 1
        if shouldPendSelection(state, songs: songs, startIndex: startIndex, intent: intent, context) {
            // Keep playing the current song while the new one downloads.
            return effects + pendSelection(&state, songs: songs, startIndex: startIndex)
        }
        state.queue.set(songs, startIndex: startIndex)
        effects += intent == .play ? [.activateSession] : []
        effects += startLoading(&state, intent: intent, startAt: nil, context, keepsSelection: true)
        return effects
    }

    private static func chooseQueueIndex(_ state: inout PlaybackState, _ index: Int, _ context: PlaybackContext) -> Effects {
        let songs = state.queue.songs
        guard songs.indices.contains(index) else { return [] }
        var effects = cancelPendingSelection(&state)
        state.selectionID += 1
        if shouldPendSelection(state, songs: songs, startIndex: index, intent: state.intent, context) {
            return effects + pendSelection(&state, songs: songs, startIndex: index)
        }
        state.queue.jump(to: index)
        effects += startLoading(&state, intent: state.intent, startAt: nil, context, keepsSelection: true)
        return effects
    }

    /// A song that has to download while another is playing waits in
    /// `pendingSelection` so the current song keeps playing until it's ready.
    private static func shouldPendSelection(_ state: PlaybackState, songs: [Song], startIndex: Int,
                                            intent: PlaybackIntent, _ context: PlaybackContext) -> Bool {
        let target = songs[startIndex]
        guard intent == .play, case .playing = state.stage,
              state.interruption == .none, target.id != state.currentSong?.id else { return false }
        return !context.isCached(target.id)
    }

    private static func pendSelection(_ state: inout PlaybackState, songs: [Song], startIndex: Int) -> Effects {
        let target = songs[startIndex]
        state.attempt += 1
        state.pendingSelection = PendingSelection(songs: songs, startIndex: startIndex, attempt: state.attempt)
        return [.obtainPendingFile(target, attempt: state.attempt)]
    }

    private static func play(_ state: inout PlaybackState, _ context: PlaybackContext) -> Effects {
        guard state.currentSong != nil else { return [] }
        if state.interruption != .none {
            // Resume as soon as the interruption ends.
            state.intent = .play
            if case .loading(var loading) = state.stage {
                loading.warm = false
                state.stage = .loading(loading)
            }
            var effects: Effects = [.persist]
            if case .active = state.interruption {
                // An interrupted app may be suspended before "interruption
                // ended" arrives, leaving playback waiting forever. An
                // explicit play is a safe point to ask whether audio is free.
                effects.append(.probeStaleInterruption(token: state.interruptionToken))
            }
            return effects
        }
        switch state.stage {
        case .loading(var loading):
            state.intent = .play
            loading.warm = false
            state.stage = .loading(loading)
            return []
        case .playing:
            state.intent = .play
            return []
        case .idle, .ready, .failed:
            // Rebuild rather than resuming a paused engine in place: a warm
            // paused engine can report running without rendering after a
            // route change.
            return [.activateSession] + startLoading(&state, intent: .play, startAt: resumePosition(state), context, keepsSelection: true)
        }
    }

    private static func pause(_ state: inout PlaybackState, _ context: PlaybackContext) -> Effects {
        state.intent = .pause
        if state.interruption != .none {
            if case .loading(var loading) = state.stage {
                loading.warm = false
                state.stage = .loading(loading)
            }
            return [.persist]
        }
        switch state.stage {
        case .playing:
            if let time = context.engine.currentTime, time.isFinite {
                state.position = time
            }
            state.stage = .ready(.unloaded)
            return [.pauseEngine, .stopEngine, .persist]
        case .ready(.loaded):
            state.stage = .ready(.unloaded)
            return [.stopEngine, .persist]
        case .loading(var loading):
            loading.warm = false
            state.stage = .loading(loading)
            return [.persist]
        case .ready(.unloaded), .idle, .failed:
            return [.persist]
        }
    }

    private static func seek(_ state: inout PlaybackState, to time: TimeInterval, _ context: PlaybackContext) -> Effects {
        let target = max(0, time)
        if abs(livePosition(state, context) - target) < 0.1 {
            state.position = target
            return []
        }
        state.position = target
        switch state.stage {
        case .playing, .ready(.loaded):
            return [.seekEngine(target), .persist]
        case .loading(var loading):
            // Applied when the engine starts.
            loading.startAt = target > 0 ? target : nil
            state.stage = .loading(loading)
            return [.persist]
        case .idle, .ready(.unloaded), .failed:
            // The next start begins at `position`.
            return [.persist]
        }
    }

    private static func updateQueue(_ state: inout PlaybackState, _ songs: [Song], _ context: PlaybackContext) -> Effects {
        guard state.currentSong != nil else { return [] }
        state.queue.replace(with: songs)
        guard let enqueued = state.enqueuedNextSongID, enqueued != state.queue.peekNext()?.id else { return [] }
        updateGapless(&state) { $0 = GaplessState() }
        return [.clearEnqueued] + prefetchIfNeeded(&state, context)
    }

    // MARK: - CarPlay

    private static func carPlayConnected(_ state: inout PlaybackState, _ context: PlaybackContext) -> Effects {
        state.isCarPlayConnected = true
        // CarPlay expects this app's audio session to be active.
        var effects: Effects = [.activateSession]
        switch state.stage {
        case .playing:
            guard context.engine.isRendering else {
                // The process was suspended before playback could update: it
                // still says playing, but the engine stopped. Rebuild paused.
                if let time = context.engine.currentTime, time.isFinite, time > 0 {
                    state.position = time
                }
                state.stage = .ready(.unloaded)
                state.intent = .pause
                effects += startLoading(&state, intent: .pause, startAt: resumePosition(state), context,
                                        keepsSelection: true, warm: true)
                return effects
            }
            return effects
        case .loading(var loading):
            // Whatever is loading continues; if it ends paused, stay warm.
            loading.warm = true
            state.stage = .loading(loading)
            return effects
        case .ready(.loaded(_, _)) where !context.engine.isLoaded:
            state.stage = .ready(.unloaded)
            state.intent = .pause
            effects += startLoading(&state, intent: .pause, startAt: resumePosition(state), context,
                                    keepsSelection: true, warm: true)
            return effects
        case .ready(.loaded(_, let gapless)):
            // Already loaded: keep it, paused and warm. Connecting must not
            // autoplay.
            state.intent = .pause
            state.stage = .ready(.loaded(warm: true, gapless: gapless))
            return effects + (context.engine.isRendering ? [.pauseEngine, .persist] : [.persist])
        case .idle, .ready(.unloaded), .failed:
            guard state.currentSong != nil else { return effects }
            // Load the song paused and keep the engine warm so the car shows
            // it as Now Playing. Connecting must not autoplay.
            effects += startLoading(&state, intent: .pause, startAt: resumePosition(state), context,
                                    keepsSelection: true, warm: true)
            return effects
        }
    }

    private static func carPlayDisconnected(_ state: inout PlaybackState, _ context: PlaybackContext) -> Effects {
        state.isCarPlayConnected = false
        switch state.stage {
        case .loading(var loading):
            loading.warm = false
            state.stage = .loading(loading)
            return []
        case .ready(.loaded(warm: true, _)):
            // Nothing needs the paused engine any more.
            state.stage = .ready(.unloaded)
            return [.stopEngine, .persist]
        case .idle, .ready, .playing, .failed:
            return []
        }
    }

    // MARK: - Loading

    /// Makes the pending selection the queue and loads it with the current
    /// intent (a pause meanwhile is respected). Keeps the selection ID.
    private static func applyPendingSelection(_ state: inout PlaybackState, _ context: PlaybackContext) -> Effects {
        guard let pending = state.pendingSelection else { return [] }
        state.pendingSelection = nil
        state.queue.set(pending.songs, startIndex: pending.startIndex)
        var effects: Effects = state.intent == .play && state.interruption == .none ? [.activateSession] : []
        effects += startLoading(&state, intent: state.intent, startAt: nil, context, keepsSelection: true)
        return effects
    }

    /// Drops a pending selection (another song was chosen, or playback
    /// stopped). Its download continues in the background and is cached.
    private static func cancelPendingSelection(_ state: inout PlaybackState) -> Effects {
        guard state.pendingSelection != nil else { return [] }
        state.pendingSelection = nil
        return [.cancelPendingFile]
    }

    /// Starts loading the current song. Unless `keepsSelection` (the load
    /// belongs to a selection already counted), this is a new selection.
    /// `warm`: end paused with the engine loaded (CarPlay).
    private static func startLoading(_ state: inout PlaybackState, intent: PlaybackIntent, startAt: TimeInterval?,
                                     _ context: PlaybackContext, keepsSelection: Bool = false, warm: Bool = false) -> Effects {
        guard let song = state.currentSong else { return [] }
        if !keepsSelection {
            state.selectionID += 1
        }
        state.attempt += 1
        state.intent = intent
        let start = max(0, startAt ?? 0)
        state.stage = .loading(LoadingState(attempt: state.attempt, needsDownload: !context.isCached(song.id),
                                            startAt: start > 0 ? start : nil, warm: warm))
        state.position = start
        state.duration = song.duration ?? 0
        var effects: Effects = []
        if case .resolving = state.interruption {
            // A new selection ends the wait for the interruption to settle.
            state.interruption = .none
            effects.append(.cancelInterruptionResolution)
        }
        effects += [.stopEngine, .obtainFile(song, attempt: state.attempt)]
        if case .active = state.interruption {
            effects.append(.probeStaleInterruption(token: state.interruptionToken))
        }
        return effects
    }

    private static func engineStarted(_ state: inout PlaybackState, attempt: Int, _ context: PlaybackContext) -> Effects {
        guard let loading = state.loading, loading.attempt == attempt, let song = state.currentSong else { return [] }
        if let duration = context.engine.duration, duration.isFinite, duration > 0 {
            state.duration = duration
        }
        state.position = loading.startAt ?? 0

        if state.interruption != .none {
            // An interruption began while starting.
            state.stage = .ready(.unloaded)
            return [.stopEngine, .persist]
        }

        switch state.intent {
        case .play:
            state.stage = .playing(GaplessState())
            var effects: Effects = context.engine.isRendering ? [] : [.resumeEngine]
            effects += [.addToRecentlyPlayed(albumID: song.albumID), .persist]
            effects += prefetchIfNeeded(&state, context)
            return effects
        case .pause where loading.warm:
            state.stage = .ready(.loaded(warm: true, gapless: GaplessState()))
            return context.engine.isRendering ? [.pauseEngine, .persist] : [.persist]
        case .pause:
            // Paused while starting.
            state.stage = .ready(.unloaded)
            return [.pauseEngine, .stopEngine, .persist]
        }
    }

    // MARK: - Engine events

    private static func engineRenderingChanged(_ state: inout PlaybackState, _ context: PlaybackContext) -> Effects {
        if context.engine.isRendering {
            let unexpected = state.interruption != .none
                || state.loading != nil
                || state.intent == .pause
                || state.currentSong == nil
            if unexpected {
                if case .ready(.loaded(warm: true, let gapless)) = state.stage, state.interruption == .none {
                    // A warm engine stays loaded; only the rendering stops.
                    state.stage = .ready(.loaded(warm: true, gapless: gapless))
                    return [.pauseEngine]
                }
                unloadIfHeld(&state)
                return [.stopEngine]
            }
            if case .ready(.loaded(_, let gapless)) = state.stage {
                state.stage = .playing(gapless)
            }
            guard case .playing = state.stage else { return [] }
            if let duration = context.engine.duration, duration.isFinite, duration > 0 {
                state.duration = duration
            }
            return [.persist] + prefetchIfNeeded(&state, context)
        }

        // Stopped rendering on its own.
        if case .playing(let gapless) = state.stage {
            if let time = context.engine.currentTime, time.isFinite, time > 0 {
                state.position = time
            }
            state.stage = .ready(context.engine.isLoaded ? .loaded(warm: false, gapless: gapless) : .unloaded)
            return [.persist]
        }
        return []
    }

    private static func engineConfigurationChanged(_ state: inout PlaybackState, _ context: PlaybackContext) -> Effects {
        guard context.engine.isLoaded,
              state.interruption != .none || state.loading != nil || state.intent != .play else {
            return engineRenderingChanged(&state, context)
        }
        if case .ready(.loaded(warm: true, _)) = state.stage, state.interruption == .none {
            // The car's audio route coming up reconfigures the engine. A warm
            // paused engine stays loaded (only rendering is stopped).
            return context.engine.isRendering ? [.pauseEngine] : []
        }
        // Only playback the reducer started may continue after the engine
        // reconfigures itself.
        unloadIfHeld(&state)
        return [.stopEngine]
    }

    private static func gaplessAdvance(_ state: inout PlaybackState, to songID: String?, _ context: PlaybackContext) -> Effects {
        guard state.interruption == .none,
              let songID, songID == state.enqueuedNextSongID,
              let next = state.queue.peekNext(), next.id == songID else { return [] }
        state.queue.next()
        state.position = 0
        state.duration = (context.engine.duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }) ?? next.duration ?? 0
        if context.engine.isRendering {
            state.stage = .playing(GaplessState())
            state.intent = .play
        } else {
            state.stage = .ready(.loaded(warm: state.keepsEngineWarm, gapless: GaplessState()))
            state.intent = .pause
        }
        return [.addToRecentlyPlayed(albumID: next.albumID), .persist] + prefetchIfNeeded(&state, context)
    }

    /// Downloads or enqueues the next song once per current song. Cached songs
    /// are always enqueued for gapless playback; the prefetch setting only
    /// controls downloading.
    private static func prefetchIfNeeded(_ state: inout PlaybackState, _ context: PlaybackContext) -> Effects {
        guard case .playing(var gapless) = state.stage,
              let current = state.currentSong,
              gapless.prefetchedForSongID != current.id,
              let next = state.queue.peekNext() else { return [] }
        defer { state.stage = .playing(gapless) }
        if context.isCached(next.id) {
            gapless.prefetchedForSongID = current.id
            guard gapless.enqueuedNextSongID == nil else { return [] }
            gapless.enqueuedNextSongID = next.id
            return [.enqueueNext(next)]
        }
        guard context.prefetchEnabled else { return [] }
        gapless.prefetchedForSongID = current.id
        return [.prefetch(next)]
    }

    /// Stops a paused engine unless it's meant to stay warm.
    private static func suspendIfPaused(_ state: inout PlaybackState, _ context: PlaybackContext) -> Effects {
        guard state.currentSong != nil, context.engine.isLoaded else { return [] }
        switch state.stage {
        case .ready(.loaded(warm: true, _)), .playing, .loading:
            return []
        case .ready:
            state.stage = .ready(.unloaded)
            return [.stopEngine]
        case .idle, .failed:
            return [.stopEngine]
        }
    }

    // MARK: - Helpers

    /// The engine no longer holds the song: playing and loaded-paused become
    /// unloaded-ready. Loading, idle and failed are unchanged.
    private static func unloadIfHeld(_ state: inout PlaybackState) {
        switch state.stage {
        case .playing, .ready(.loaded):
            state.stage = .ready(.unloaded)
        case .idle, .loading, .ready(.unloaded), .failed:
            break
        }
    }

    private static func updateGapless(_ state: inout PlaybackState, _ update: (inout GaplessState) -> Void) {
        switch state.stage {
        case .playing(var gapless):
            update(&gapless)
            state.stage = .playing(gapless)
        case .ready(.loaded(let warm, var gapless)):
            update(&gapless)
            state.stage = .ready(.loaded(warm: warm, gapless: gapless))
        case .idle, .loading, .ready(.unloaded), .failed:
            break
        }
    }

    // MARK: - Positions

    /// The current position: the engine's while it holds the song, otherwise
    /// the last captured one.
    static func livePosition(_ state: PlaybackState, _ context: PlaybackContext) -> TimeInterval {
        if state.isEngineLoaded, let time = context.engine.currentTime, time.isFinite {
            return max(0, time)
        }
        return state.position
    }

    private static func resumePosition(_ state: PlaybackState) -> TimeInterval? {
        state.position > 0 ? state.position : nil
    }
}
