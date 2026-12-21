import Foundation
import Testing
@testable import MusicClient

/// Drives the pure reducer the way the coordinator does.
private struct Harness {
    var state = PlaybackState()
    var cached: Set<String> = []
    var engine = PlaybackContext.Engine()
    var prefetchEnabled = true
    var isCarAudioRoute = false

    var context: PlaybackContext {
        let cached = cached
        return PlaybackContext(engine: engine, isCached: { cached.contains($0) },
                               prefetchEnabled: prefetchEnabled, isCarAudioRoute: isCarAudioRoute)
    }

    @discardableResult
    mutating func send(_ event: PlaybackEvent) -> [PlaybackEffect] {
        PlaybackReducer.reduce(&state, event, context)
    }

    var attempt: Int { state.attempt }
    var snapshot: PlaybackSnapshot { PlaybackSnapshot(state) }

    /// Plays `songs` from `index` and completes the load and engine start.
    mutating func startPlaying(_ songs: [Song], at index: Int = 0) {
        send(.playQueue(songs, startIndex: index, intent: .play))
        send(.fileReady(attempt: attempt, url))
        engine = .init(currentTime: 0, duration: 200, isRendering: true, isLoaded: true)
        send(.engineStarted(attempt: attempt))
    }

    let url = URL(fileURLWithPath: "/tmp/song.m4a")
}

private let songs = (1...3).map { (number: Int) in TestData.song("s\(number)", track: number) }

@Suite struct PlaybackLoadingTests {
    @Test func playingACachedSongLoadsWithoutDownloadIndicator() {
        var h = Harness()
        h.cached = ["s1"]
        let effects = h.send(.playQueue(songs, startIndex: 0, intent: .play))
        #expect(effects == [.activateSession, .stopEngine, .obtainFile(songs[0], attempt: 1)])
        #expect(h.state.phase == .loading(attempt: 1, needsDownload: false))
        #expect(h.snapshot.currentSong == songs[0])
        #expect(h.snapshot.isLoading == false)
        #expect(h.snapshot.intent == .play)
    }

    @Test func uncachedSongShowsLoadingImmediately() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 1, intent: .play))
        #expect(h.snapshot.isLoading)
        #expect(h.snapshot.currentSong == songs[1])
    }

    @Test func fileReadyStartsTheEngine() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        let effects = h.send(.fileReady(attempt: 1, h.url))
        #expect(effects == [.startEngine(songs[0], h.url, startAt: nil, thenPause: false, attempt: 1)])
    }

    @Test func staleResultsAreIgnored() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.send(.playQueue(songs, startIndex: 1, intent: .play))
        #expect(h.send(.fileReady(attempt: 1, h.url)).isEmpty)
        #expect(h.send(.engineStarted(attempt: 1)).isEmpty)
        #expect(h.send(.fileFailed(attempt: 1)).isEmpty)
        #expect(h.state.phase == .loading(attempt: 2, needsDownload: true))
        #expect(h.state.currentSong == songs[1])
    }

    @Test func engineStartedBeginsPlaybackAndPrefetches() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.send(.fileReady(attempt: 1, h.url))
        h.engine = .init(currentTime: 0, duration: 201, isRendering: true, isLoaded: true)
        let effects = h.send(.engineStarted(attempt: 1))
        #expect(effects == [.addToRecentlyPlayed(albumID: "al"), .persist, .prefetch(songs[1])])
        #expect(h.state.phase == .playing)
        #expect(h.state.duration == 201)
        #expect(h.snapshot.isPlaying)
    }

    @Test func cachedNextSongIsEnqueuedEvenWithPrefetchOff() {
        var h = Harness()
        h.cached = ["s2"]
        h.prefetchEnabled = false
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.send(.fileReady(attempt: 1, h.url))
        h.engine = .init(currentTime: 0, duration: 200, isRendering: true, isLoaded: true)
        let effects = h.send(.engineStarted(attempt: 1))
        #expect(effects.contains(.enqueueNext(songs[1])))
        #expect(h.state.enqueuedNextSongID == "s2")
    }

    @Test func uncachedNextIsNotDownloadedWithPrefetchOff() {
        var h = Harness()
        h.prefetchEnabled = false
        h.startPlaying(songs)
        #expect(h.state.gapless?.prefetchedForSongID == nil)
        #expect(!h.send(.engineRenderingChanged).contains(.prefetch(songs[1])))
    }

    @Test func prefetchCompletionEnqueuesTheNextSong() {
        var h = Harness()
        h.startPlaying(songs)
        #expect(h.send(.prefetchCompleted(songID: "s2")) == [.enqueueNext(songs[1])])
        #expect(h.send(.prefetchCompleted(songID: "s2")).isEmpty)
        h.send(.enqueueFailed(songID: "s2"))
        #expect(h.state.enqueuedNextSongID == nil)
    }

    @Test func failureLeavesTheSongCurrentAndPaused() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.send(.fileFailed(attempt: 1))
        #expect(h.state.phase == .failed)
        #expect(h.state.intent == .pause)
        #expect(h.snapshot.preparationFailed)
        // Playing again retries.
        let effects = h.send(.setIntent(.play))
        #expect(effects.contains(.obtainFile(songs[0], attempt: 2)))
    }

    @Test func pausedSongIsReadyWithoutStartingTheEngine() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .pause))
        let effects = h.send(.fileReady(attempt: 1, h.url))
        #expect(effects == [.persist])
        #expect(h.state.phase == .ready)
        #expect(!h.state.isEngineLoaded)
    }
}

@Suite struct PlaybackTransportTests {
    @Test func pauseCapturesPositionAndStopsTheEngine() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 42
        let effects = h.send(.setIntent(.pause))
        #expect(effects == [.pauseEngine, .stopEngine, .persist])
        #expect(h.state.phase == .ready)
        #expect(h.state.position == 42)
        #expect(!h.state.isEngineLoaded)
    }

    @Test func resumeRebuildsFromTheSavedPosition() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 42
        h.send(.setIntent(.pause))
        h.engine = .init()
        h.cached = ["s1"]
        let effects = h.send(.setIntent(.play))
        #expect(effects == [.activateSession, .stopEngine, .obtainFile(songs[0], attempt: 2)])
        #expect(h.state.loading?.startAt == 42)
        #expect(h.send(.fileReady(attempt: 2, h.url)) == [.startEngine(songs[0], h.url, startAt: 42, thenPause: false, attempt: 2)])
    }

    @Test func pauseDuringLoadingEndsPausedAfterStart() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.send(.fileReady(attempt: 1, h.url))
        h.send(.setIntent(.pause))
        h.engine = .init(currentTime: 0, duration: 200, isRendering: true, isLoaded: true)
        let effects = h.send(.engineStarted(attempt: 1))
        #expect(effects == [.pauseEngine, .stopEngine, .persist])
        #expect(h.state.phase == .ready)
        #expect(h.state.intent == .pause)
    }

    @Test func toggleWhileLoadingPausesTheRequest() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.send(.togglePlayPause)
        #expect(h.state.intent == .pause)
        h.send(.togglePlayPause)
        #expect(h.state.intent == .play)
    }

    @Test func toggleFromPlaying() {
        var h = Harness()
        h.startPlaying(songs)
        h.send(.togglePlayPause)
        #expect(h.state.intent == .pause)
        #expect(h.state.phase == .ready)
    }

    @Test func nextKeepsTheIntent() {
        var h = Harness()
        h.cached = ["s2", "s3"]
        h.startPlaying(songs)
        h.send(.next)
        #expect(h.state.currentSong == songs[1])
        #expect(h.state.intent == .play)
        #expect(h.state.phase == .loading(attempt: 2, needsDownload: false))

        h.send(.setIntent(.pause))
        h.send(.next)
        #expect(h.state.intent == .pause)
        #expect(h.state.currentSong == songs[2])
        #expect(h.send(.next).isEmpty)
    }

    @Test func nextToUncachedSongKeepsCurrentPlaying() {
        var h = Harness()
        h.startPlaying(songs)
        let effects = h.send(.next)
        #expect(effects == [.obtainPendingFile(songs[1], attempt: 2)])
        #expect(h.state.currentSong == songs[0])
        #expect(h.state.phase == .playing)
        #expect(h.state.pendingSelection?.song == songs[1])
        #expect(h.state.selectionID == 2)
    }

    @Test func previousToUncachedSongKeepsCurrentPlaying() {
        var h = Harness()
        h.cached = ["s2"]
        h.startPlaying(songs, at: 1)
        h.engine.currentTime = 1
        let effects = h.send(.previous)
        #expect(effects == [.obtainPendingFile(songs[0], attempt: 2)])
        #expect(h.state.currentSong == songs[1])
        #expect(h.state.phase == .playing)
        #expect(h.state.pendingSelection?.song == songs[0])
    }

    @Test func previousRestartsAfterTwoSeconds() {
        var h = Harness()
        h.cached = ["s1", "s2"]
        h.startPlaying(songs, at: 1)
        h.engine.currentTime = 30
        #expect(h.send(.previous) == [.seekEngine(0), .persist])
        #expect(h.state.currentSong == songs[1])
        h.engine.currentTime = 1
        h.send(.previous)
        #expect(h.state.currentSong == songs[0])
    }

    @Test func previousOnFirstSongRestarts() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 1
        #expect(h.send(.previous) == [.seekEngine(0), .persist])
    }

    @Test func seekWhileUnloadedIsAppliedOnStart() {
        var h = Harness()
        h.send(.restore(songs, index: 0, position: 10))
        #expect(h.send(.seek(80)) == [.persist])
        #expect(h.state.position == 80)
        #expect(h.state.loading == nil)
        h.send(.setIntent(.play))
        #expect(h.state.loading?.startAt == 80)
    }

    @Test func seekWhileLoadedSeeksTheEngine() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 5
        #expect(h.send(.seek(-3)) == [.seekEngine(0), .persist])
        h.engine.currentTime = 0
        // Already there: nothing to do.
        #expect(h.send(.seek(0.05)).isEmpty)
    }

    @Test func stopClearsEverything() {
        var h = Harness()
        h.startPlaying(songs)
        let effects = h.send(.stop)
        #expect(effects == [.cancelInterruptionResolution, .stopEngine, .clearPersisted, .deactivateSession])
        #expect(h.state.currentSong == nil)
        #expect(h.state.phase == .idle)
        h.isCarAudioRoute = true
        h.startPlaying(songs)
        #expect(!h.send(.stop).contains(.deactivateSession))
    }

    @Test func restoreMakesTheSongCurrentWithoutTouchingTheSession() {
        var h = Harness()
        let effects = h.send(.restore(songs, index: 2, position: 61))
        #expect(effects.isEmpty)
        #expect(h.state.currentSong == songs[2])
        #expect(h.state.phase == .ready)
        #expect(h.state.intent == .pause)
        #expect(h.state.position == 61)
        // Never replaces a current song.
        h.send(.restore(songs, index: 0, position: 0))
        #expect(h.state.currentSong == songs[2])
    }

    @Test func updateQueueClearsAStaleEnqueuedSong() {
        var h = Harness()
        h.cached = ["s2", "s3"]
        h.startPlaying(songs)
        #expect(h.state.enqueuedNextSongID == "s2")
        let effects = h.send(.updateQueue([songs[0], songs[2]]))
        #expect(effects == [.clearEnqueued, .enqueueNext(songs[2])])
        #expect(h.state.enqueuedNextSongID == "s3")
    }
}

@Suite struct PlaybackEngineEventTests {
    @Test func unexpectedRenderingIsStopped() {
        var h = Harness()
        h.send(.restore(songs, index: 0, position: 0))
        h.engine = .init(currentTime: 0, duration: 100, isRendering: true, isLoaded: true)
        #expect(h.send(.engineRenderingChanged) == [.stopEngine])
    }

    @Test func renderingStoppedOnItsOwn() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine = .init(currentTime: 33, duration: 200, isRendering: false, isLoaded: false)
        h.send(.engineRenderingChanged)
        #expect(h.state.phase == .ready)
        #expect(h.state.position == 33)
        #expect(h.state.intent == .play)
        // Play rebuilds.
        #expect(h.send(.setIntent(.play)).contains(.obtainFile(songs[0], attempt: 2)))
    }

    @Test func configurationChangeStopsUnwantedPlayback() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.engine = .init(currentTime: 0, duration: 100, isRendering: true, isLoaded: true)
        #expect(h.send(.engineConfigurationChanged) == [.stopEngine])
    }

    @Test func gaplessAdvance() {
        var h = Harness()
        h.cached = ["s2"]
        h.startPlaying(songs)
        h.engine = .init(currentTime: 0, duration: 180, isRendering: true, isLoaded: true)
        let effects = h.send(.engineNowPlayingChanged(songID: "s2"))
        #expect(h.state.currentSong == songs[1])
        #expect(h.state.position == 0)
        #expect(h.state.duration == 180)
        #expect(h.state.phase == .playing)
        #expect(effects.prefix(2) == [.addToRecentlyPlayed(albumID: "al"), .persist])
        #expect(effects.contains(.prefetch(songs[2])))
    }

    @Test func nowPlayingForTheStartedSongIsIgnored() {
        var h = Harness()
        h.startPlaying(songs)
        #expect(h.send(.engineNowPlayingChanged(songID: "s1")).isEmpty)
        #expect(h.send(.engineNowPlayingChanged(songID: nil)).isEmpty)
        #expect(h.state.currentSong == songs[0])
    }

    @Test func endOfAudioAdvancesOrStopsOnTheFirstSong() {
        var h = Harness()
        h.startPlaying(songs, at: 1)
        h.send(.engineEndOfAudio)
        #expect(h.state.currentSong == songs[2])
        #expect(h.state.intent == .play)

        h.state.stage = .playing(GaplessState())
        h.send(.engineEndOfAudio)
        #expect(h.state.currentSong == songs[0])
        #expect(h.state.intent == .pause)
    }
}

@Suite struct PlaybackInterruptionTests {
    @Test func interruptionStopsAndKeepsIntent() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 77
        let effects = h.send(.interruptionBegan)
        #expect(effects == [.cancelInterruptionResolution, .stopEngine, .persist])
        #expect(h.state.position == 77)
        #expect(h.state.intent == .play)
        #expect(h.state.phase == .ready)
        #expect(h.snapshot.isInterrupted)
    }

    @Test func resumesWhenAllowed() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 77
        h.send(.interruptionBegan)
        h.engine = .init()
        let ended = h.send(.interruptionEnded(shouldResume: true))
        #expect(ended == [.stopEngine, .persist, .resolveInterruptionEnd(shouldResume: true, wantsPlayback: true, token: 1)])
        let resolved = h.send(.interruptionResolved(token: 1, resumeAllowed: true))
        #expect(resolved.contains(.obtainFile(songs[0], attempt: 2)))
        #expect(h.state.loading?.startAt == 77)
        #expect(!h.snapshot.isInterrupted)
    }

    @Test func doesNotTakeAudioBackFromAnotherApp() {
        var h = Harness()
        h.startPlaying(songs)
        h.send(.interruptionBegan)
        h.send(.interruptionEnded(shouldResume: false))
        let effects = h.send(.interruptionResolved(token: 1, resumeAllowed: false))
        #expect(effects == [.stopEngine, .persist])
        #expect(h.state.intent == .pause)
        // The next explicit play works immediately.
        #expect(h.send(.setIntent(.play)).contains(.obtainFile(songs[0], attempt: 2)))
    }

    @Test func pauseDuringInterruptionSuppressesResume() {
        var h = Harness()
        h.startPlaying(songs)
        h.send(.interruptionBegan)
        h.send(.setIntent(.pause))
        h.send(.interruptionEnded(shouldResume: true))
        let effects = h.send(.interruptionResolved(token: 1, resumeAllowed: true))
        #expect(effects == [.stopEngine, .persist])
        #expect(h.state.intent == .pause)
    }

    @Test func playDuringInterruptionResumesWhenItEnds() {
        var h = Harness()
        h.send(.restore(songs, index: 0, position: 5))
        h.send(.interruptionBegan)
        #expect(h.send(.setIntent(.play)) == [.persist, .probeStaleInterruption(token: 1)])
        h.send(.interruptionEnded(shouldResume: false))
        #expect(h.send(.interruptionResolved(token: 1, resumeAllowed: true)).contains(.obtainFile(songs[0], attempt: 1)))
    }

    @Test func staleInterruptionRecoversOnPlay() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 44
        h.send(.interruptionBegan)
        #expect(h.send(.setIntent(.play)) == [.persist, .probeStaleInterruption(token: 1)])
        let effects = h.send(.interruptionRecovered(token: 1))
        #expect(effects.contains(.obtainFile(songs[0], attempt: 2)))
        #expect(h.state.interruption == .none)
        #expect(h.state.intent == .play)
        #expect(h.state.loading?.startAt == 44)
        #expect(!h.snapshot.isInterrupted)
    }

    @Test func toggleDuringInterruptionRequestsPlay() {
        var h = Harness()
        h.startPlaying(songs)
        h.send(.interruptionBegan)
        #expect(h.state.intent == .play)
        #expect(h.send(.togglePlayPause) == [.persist, .probeStaleInterruption(token: 1)])
        #expect(h.state.intent == .play)
    }

    @Test func staleInterruptionProbeResultIsIgnoredAfterANewInterruption() {
        var h = Harness()
        h.startPlaying(songs)
        h.send(.interruptionBegan)
        h.send(.interruptionEnded(shouldResume: true))
        h.send(.interruptionBegan)
        #expect(h.state.interruption == .active)
        #expect(h.send(.interruptionRecovered(token: 1)).isEmpty)
        #expect(h.state.interruption == .active)
    }

    @Test func choosingASongWhileInterruptedProbesRecovery() {
        var h = Harness()
        h.startPlaying(songs)
        h.send(.interruptionBegan)
        let effects = h.send(.playQueue(songs, startIndex: 2, intent: .play))
        #expect(effects.contains(.probeStaleInterruption(token: 1)))
        #expect(h.state.currentSong == songs[2])
    }

    @Test func secondInterruptionWhileResolvingInvalidatesTheFirst() {
        var h = Harness()
        h.startPlaying(songs)
        h.send(.interruptionBegan)
        h.send(.interruptionEnded(shouldResume: true))
        h.send(.interruptionBegan)
        #expect(h.state.interruption == .active)
        #expect(h.send(.interruptionResolved(token: 1, resumeAllowed: true)).isEmpty)
        h.send(.interruptionEnded(shouldResume: true))
        #expect(h.state.interruption == .resolving(token: 2))
    }

    @Test func fileArrivingDuringInterruptionWaits() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.send(.interruptionBegan)
        #expect(h.send(.fileReady(attempt: 1, h.url)) == [.persist])
        #expect(h.state.phase == .ready)
        h.send(.interruptionEnded(shouldResume: true))
        #expect(h.send(.interruptionResolved(token: 1, resumeAllowed: true)).contains(.obtainFile(songs[0], attempt: 2)))
    }

    @Test func startDeferredByInterruptionWaits() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.send(.fileReady(attempt: 1, h.url))
        h.send(.interruptionBegan)
        #expect(h.send(.engineStartDeferred(attempt: 1)) == [.persist])
        #expect(h.state.phase == .ready)
    }

    @Test func engineStartingAsInterruptionBeginsIsStopped() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        h.send(.fileReady(attempt: 1, h.url))
        h.send(.interruptionBegan)
        h.engine = .init(currentTime: 0, duration: 100, isRendering: true, isLoaded: true)
        #expect(h.send(.engineStarted(attempt: 1)) == [.stopEngine, .persist])
        #expect(!h.state.isEngineLoaded)
    }

    @Test func newSelectionEndsTheSettleWait() {
        var h = Harness()
        h.startPlaying(songs)
        h.send(.interruptionBegan)
        h.send(.interruptionEnded(shouldResume: true))
        let effects = h.send(.playQueue(songs, startIndex: 2, intent: .play))
        #expect(effects.contains(.cancelInterruptionResolution))
        #expect(h.state.interruption == .none)
    }

    @Test func systemAutoRestartDuringInterruptionIsStopped() {
        var h = Harness()
        h.startPlaying(songs)
        h.send(.interruptionBegan)
        h.engine = .init(currentTime: 0, duration: 100, isRendering: true, isLoaded: true)
        #expect(h.send(.engineRenderingChanged) == [.stopEngine])
    }

    @Test func mediaServicesResetRebuilds() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 12
        let effects = h.send(.mediaServicesReset)
        #expect(effects.starts(with: [.cancelInterruptionResolution, .stopEngine, .reconfigureSession, .persist]))
        #expect(effects.contains(.obtainFile(songs[0], attempt: 2)))
        #expect(h.state.loading?.startAt == 12)
    }
}

@Suite struct PlaybackRouteTests {
    @Test func unpluggingHeadphonesPauses() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 9
        let effects = h.send(.routeChanged(oldDeviceUnavailable: true))
        #expect(effects == [.pauseEngine, .stopEngine, .persist])
        #expect(h.state.intent == .pause)
    }

    @Test func otherRouteChangesKeepPlaying() {
        var h = Harness()
        h.startPlaying(songs)
        #expect(h.send(.routeChanged(oldDeviceUnavailable: false)).isEmpty)
        #expect(h.state.phase == .playing)
    }

    @Test func carRouteActivatesTheSession() {
        var h = Harness()
        h.isCarAudioRoute = true
        h.send(.restore(songs, index: 0, position: 0))
        #expect(h.send(.routeChanged(oldDeviceUnavailable: false)) == [.activateSession])
    }

    @Test func backgroundStopsAPausedEngineAndPersists() {
        var h = Harness()
        h.send(.restore(songs, index: 0, position: 0))
        h.engine = .init(currentTime: 3, duration: 100, isRendering: false, isLoaded: true)
        #expect(h.send(.appDidEnterBackground) == [.stopEngine, .persist])
        #expect(h.send(.appDidBecomeActive) == [.stopEngine])
    }

    @Test func backgroundWhilePlayingCapturesPosition() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 55
        #expect(h.send(.appDidEnterBackground) == [.persist])
        #expect(h.state.position == 55)
    }

    @Test func becomingActiveReconcilesStalePlaying() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 33
        h.engine.isRendering = false
        #expect(h.send(.appDidBecomeActive) == [.stopEngine])
        #expect(h.state.phase == .ready)
        #expect(!h.state.isEngineLoaded)
        #expect(h.state.position == 33)
        #expect(!h.snapshot.isPlaying)
    }
}

@Suite struct PlaybackCarPlayTests {
    @Test func connectingPreparesTheSavedSongWarmAndPaused() {
        var h = Harness()
        h.cached = ["s1"]
        h.send(.restore(songs, index: 0, position: 20))
        let effects = h.send(.carPlayConnected)
        #expect(effects == [.activateSession, .stopEngine, .obtainFile(songs[0], attempt: 1)])
        #expect(h.state.intent == .pause)
        #expect(h.state.keepsEngineWarm)
        #expect(h.send(.fileReady(attempt: 1, h.url)) == [.startEngine(songs[0], h.url, startAt: 20, thenPause: true, attempt: 1)])
        h.engine = .init(currentTime: 20, duration: 200, isRendering: false, isLoaded: true)
        #expect(h.send(.engineStarted(attempt: 1)) == [.persist])
        #expect(h.state.phase == .ready)
        #expect(h.state.isEngineLoaded)
        // Recently Played isn't touched by a paused prepare.
    }

    @Test func connectingWhilePlayingOnlyActivates() {
        var h = Harness()
        h.startPlaying(songs)
        #expect(h.send(.carPlayConnected) == [.activateSession])
        #expect(h.state.intent == .play)
    }

    @Test func connectingWhenStateStalePlayingRebuildsPaused() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.currentTime = 12
        h.engine.isRendering = false
        let effects = h.send(.carPlayConnected)
        #expect(effects == [.activateSession, .stopEngine, .obtainFile(songs[0], attempt: 2)])
        #expect(h.state.intent == .pause)
        #expect(h.state.keepsEngineWarm)
        #expect(!h.snapshot.isPlaying)
    }

    @Test func connectingWhileLoadingKeepsTheLoad() {
        var h = Harness()
        h.send(.playQueue(songs, startIndex: 0, intent: .play))
        #expect(h.send(.carPlayConnected) == [.activateSession])
        #expect(h.state.intent == .play)
    }

    @Test func playAfterWarmPrepareStartsPlayback() {
        var h = Harness()
        h.send(.restore(songs, index: 0, position: 20))
        h.send(.carPlayConnected)
        h.send(.setIntent(.play))
        h.send(.fileReady(attempt: 1, h.url))
        h.engine = .init(currentTime: 20, duration: 200, isRendering: false, isLoaded: true)
        let effects = h.send(.engineStarted(attempt: 1))
        #expect(effects.first == .resumeEngine)
        #expect(h.state.phase == .playing)
    }
}

struct PlaybackQueueTests {
    @Test func navigation() {
        var queue = PlaybackQueue(songs: songs, index: 0)
        #expect(queue.hasNext && !queue.hasPrevious)
        #expect(queue.next() == songs[1])
        #expect(queue.peekNext() == songs[2])
        #expect(queue.previous() == songs[0])
        #expect(queue.jump(to: 5) == nil)
        #expect(queue.jump(to: 2) == songs[2])
        #expect(queue.next() == nil)
    }

    @Test func clampsStartIndex() {
        #expect(PlaybackQueue(songs: songs, index: 10).currentSong == songs[2])
        #expect(PlaybackQueue(songs: [], index: 3).currentSong == nil)
    }

    @Test func replaceKeepsTheCurrentSong() {
        var queue = PlaybackQueue(songs: songs, index: 1)
        queue.replace(with: [songs[1], songs[2]])
        #expect(queue.currentSong == songs[1])
        #expect(queue.index == 0)
        queue.replace(with: [songs[0]])
        #expect(queue.currentSong == songs[1])
        #expect(queue.songs.count == 2)
    }
}

/// A warm engine (loaded and paused for CarPlay) stays loaded until CarPlay
/// disconnects or the user plays or pauses.
@Suite struct PlaybackWarmEngineTests {
    /// Restored, connected, started paused and warm.
    private func warmHarness() -> Harness {
        var h = Harness()
        h.cached = ["s1"]
        h.send(.restore(songs, index: 0, position: 20))
        h.send(.carPlayConnected)
        h.send(.fileReady(attempt: 1, h.url))
        h.engine = .init(currentTime: 20, duration: 200, isRendering: false, isLoaded: true)
        h.send(.engineStarted(attempt: 1))
        #expect(h.state.stage == .ready(.loaded(warm: true, gapless: GaplessState())))
        return h
    }

    @Test func survivesAppLifecycleAndRouteEvents() {
        var h = warmHarness()
        #expect(!h.send(.appDidEnterBackground).contains(.stopEngine))
        #expect(!h.send(.appDidBecomeActive).contains(.stopEngine))
        #expect(!h.send(.routeChanged(oldDeviceUnavailable: false)).contains(.stopEngine))
        #expect(h.state.keepsEngineWarm)
        #expect(h.state.isEngineLoaded)
    }

    @Test func survivesEngineReconfiguration() {
        var h = warmHarness()
        // The car's route comes up: the engine reconfigures, still paused.
        #expect(h.send(.engineConfigurationChanged) == [])
        #expect(h.state.keepsEngineWarm)
        // If it restarted rendering by itself, only the rendering stops.
        h.engine.isRendering = true
        #expect(h.send(.engineConfigurationChanged) == [.pauseEngine])
        #expect(h.send(.engineRenderingChanged) == [.pauseEngine])
        #expect(h.state.keepsEngineWarm)
    }

    @Test func connectingWithALoadedPausedEngineMakesItWarm() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.isRendering = false
        h.send(.engineRenderingChanged)
        #expect(h.state.stage == .ready(.loaded(warm: false, gapless: GaplessState(enqueuedNextSongID: nil, prefetchedForSongID: "s1"))))
        h.send(.carPlayConnected)
        #expect(h.state.keepsEngineWarm)
        #expect(!h.send(.appDidEnterBackground).contains(.stopEngine))
    }

    @Test func disconnectingReleasesIt() {
        var h = warmHarness()
        #expect(h.send(.carPlayDisconnected) == [.stopEngine, .persist])
        #expect(h.state.stage == .ready(.unloaded))
        // Without CarPlay, a paused loaded engine is suspended as before.
        #expect(h.send(.carPlayDisconnected) == [])
    }

    @Test func playingOrPausingEndsIt() {
        var h = warmHarness()
        h.send(.setIntent(.pause))
        #expect(!h.state.keepsEngineWarm)
        #expect(h.state.stage == .ready(.unloaded))

        var played = warmHarness()
        played.send(.setIntent(.play))
        #expect(!played.state.keepsEngineWarm)
        #expect(played.state.loading != nil)
    }

    @Test func notWarmStillSuspendsInTheBackground() {
        var h = Harness()
        h.startPlaying(songs)
        h.engine.isRendering = false
        h.send(.engineRenderingChanged)
        #expect(h.send(.appDidEnterBackground).contains(.stopEngine))
        #expect(h.state.stage == .ready(.unloaded))
    }
}
