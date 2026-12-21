import Foundation
import Testing
@testable import MusicClient

// MARK: - Fakes

@MainActor
final class FakeEngine: PlaybackEngine {
    let events: AsyncStream<EngineEvent>
    private let continuation: AsyncStream<EngineEvent>.Continuation

    var currentTime: TimeInterval?
    var duration: TimeInterval?
    var isRendering = false
    var isLoaded = false
    var playedSongIDs: [String] = []
    var enqueuedSongIDs: [String] = []
    var seeks: [TimeInterval] = []
    var stopCount = 0
    var playError: Error?

    init() {
        (events, continuation) = AsyncStream<EngineEvent>.makeStream()
    }

    func emit(_ event: EngineEvent) { continuation.yield(event) }

    func play(url: URL, songID: String, startAt: TimeInterval?) throws {
        if let playError { throw playError }
        playedSongIDs.append(songID)
        currentTime = startAt ?? 0
        if let startAt { seeks.append(startAt) }
        duration = 200
        isRendering = true
        isLoaded = true
    }
    func enqueue(url: URL, songID: String) throws { enqueuedSongIDs.append(songID) }
    func clearEnqueued() { enqueuedSongIDs.removeAll() }
    func pause() { isRendering = false }
    func resume() -> Bool { guard isLoaded else { return false }; isRendering = true; return true }
    func stop() {
        stopCount += 1
        isRendering = false
        isLoaded = false
        currentTime = nil
        enqueuedSongIDs.removeAll()
    }
    func seek(to time: TimeInterval) -> Bool { seeks.append(time); currentTime = time; return true }
}

@MainActor
final class FakeSession: AudioSessionControlling {
    let events: AsyncStream<AudioSessionEvent>
    private let continuation: AsyncStream<AudioSessionEvent>.Continuation
    var isCarAudioRoute = false
    var activationFailuresRemaining = 0
    var activateCount = 0
    var deactivateCount = 0
    var resumeAllowed = true
    var staleInterruptionRecoverable = true

    init() {
        (events, continuation) = AsyncStream<AudioSessionEvent>.makeStream()
    }

    func emit(_ event: AudioSessionEvent) { continuation.yield(event) }

    func configure() {}
    func activate() -> Bool {
        activateCount += 1
        if activationFailuresRemaining > 0 {
            activationFailuresRemaining -= 1
            return false
        }
        return true
    }
    func deactivate() { deactivateCount += 1 }
    func resolveInterruptionEnd(shouldResume: Bool, wantsPlayback: Bool) async -> Bool { resumeAllowed }
    func canRecoverStaleInterruption() async -> Bool { staleInterruptionRecoverable }
}

@MainActor
final class FakeMedia: PlaybackMediaProviding {
    var cachedFiles: [String: URL] = [:]
    var albums: [String: [Song]] = [:]
    var recentlyPlayed: [String] = []
    private var pending: [String: [CheckedContinuation<URL, Error>]] = [:]

    func cache(_ songID: String) { cachedFiles[songID] = URL(fileURLWithPath: "/tmp/\(songID).m4a") }

    func cachedFileURL(for songID: String) -> URL? { cachedFiles[songID] }
    func isCached(songID: String) -> Bool { cachedFiles[songID] != nil }
    func prepareForPlayback(_ song: Song) async throws -> URL {
        if let url = cachedFiles[song.id] { return url }
        return try await withCheckedThrowingContinuation { pending[song.id, default: []].append($0) }
    }
    func addToRecentlyPlayed(albumID: String) { recentlyPlayed.append(albumID) }
    func songs(forAlbumID albumID: String) -> [Song] { albums[albumID] ?? [] }

    /// Finishes a pending download.
    func completeDownload(_ songID: String) {
        cache(songID)
        for continuation in pending.removeValue(forKey: songID) ?? [] {
            continuation.resume(returning: cachedFiles[songID]!)
        }
    }

    var pendingSongIDs: Set<String> { Set(pending.keys) }

    /// Fails a pending download.
    func failDownload(_ songID: String) {
        for continuation in pending.removeValue(forKey: songID) ?? [] {
            continuation.resume(throwing: URLError(.notConnectedToInternet))
        }
    }
}

@MainActor
final class FakeNowPlaying: NowPlayingPublishing {
    var updates: [(song: Song?, isPlaying: Bool, elapsed: TimeInterval)] = []
    func update(_ snapshot: PlaybackSnapshot, elapsed: TimeInterval) {
        updates.append((snapshot.currentSong, snapshot.isPlaying, elapsed))
    }
}

@MainActor
final class FakeRemoteCommands: RemoteCommandHandling {
    var handler: (@MainActor (RemoteCommand) -> Bool)?
    var lastSnapshot: PlaybackSnapshot?
    func register(handler: @escaping @MainActor (RemoteCommand) -> Bool) { self.handler = handler }
    func updateAvailability(_ snapshot: PlaybackSnapshot) { lastSnapshot = snapshot }
}

@MainActor
final class FakePersistence: PlaybackPersisting {
    var saved: SavedPlaybackState?
    func load() -> SavedPlaybackState? { saved }
    func save(_ state: SavedPlaybackState) { saved = state }
    func clear() { saved = nil }
}

@MainActor
struct Rig {
    let engine = FakeEngine()
    let session = FakeSession()
    let media = FakeMedia()
    let nowPlaying = FakeNowPlaying()
    let remote = FakeRemoteCommands()
    let persistence = FakePersistence()
    let coordinator: PlaybackCoordinator

    init() {
        let settings = AppSettings(defaults: UserDefaults(suiteName: "PlaybackCoordinatorTests-\(UUID().uuidString)")!, groupDefaults: nil)
        coordinator = PlaybackCoordinator(engine: engine, session: session, media: media, nowPlaying: nowPlaying,
                                          remoteCommands: remote, persistence: persistence, settings: settings)
    }
}

/// Lets queued tasks (stream listeners, download completions) run.
@MainActor
func settle(_ iterations: Int = 20) async {
    for _ in 0..<iterations {
        await Task.yield()
    }
}

@MainActor
func waitUntil(timeout: Duration = .seconds(2), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

private let songs = (1...3).map { (number: Int) in TestData.song("s\(number)", track: number) }

// MARK: - Tests

@MainActor
struct PlaybackCoordinatorTests {
    @Test func cachedSongStartsImmediately() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.coordinator.play(queue: songs, startIndex: 0)

        #expect(rig.engine.playedSongIDs == ["s1"])
        #expect(rig.coordinator.isPlaying)
        #expect(rig.coordinator.snapshot.isLoading == false)
        #expect(rig.media.recentlyPlayed == ["al"])
        #expect(rig.nowPlaying.updates.last?.song == songs[0])
        #expect(rig.nowPlaying.updates.last?.isPlaying == true)
        #expect(rig.remote.lastSnapshot?.hasNext == true)
        #expect(rig.persistence.saved?.songID == "s1")
    }

    @Test func uncachedSongShowsLoadingThenPlays() async {
        let rig = Rig()
        rig.coordinator.play(queue: songs, startIndex: 0)
        #expect(rig.coordinator.isLoading)
        #expect(rig.coordinator.currentSong == songs[0])
        await settle()
        #expect(rig.media.pendingSongIDs.contains("s1"))

        rig.media.completeDownload("s1")
        #expect(await waitUntil { rig.coordinator.isPlaying })
        #expect(rig.engine.playedSongIDs == ["s1"])
        #expect(!rig.coordinator.isLoading)
    }

    @Test func newerSelectionSupersedesAPendingDownload() async {
        let rig = Rig()
        rig.coordinator.play(queue: songs, startIndex: 0)
        await settle()
        rig.media.cache("s2")
        rig.coordinator.play(queue: songs, startIndex: 1)
        #expect(rig.engine.playedSongIDs == ["s2"])

        rig.media.completeDownload("s1")
        await settle()
        #expect(rig.engine.playedSongIDs == ["s2"])
        #expect(rig.coordinator.currentSong == songs[1])
    }

    @Test func pauseAndResumeRebuildFromPosition() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.coordinator.play(queue: songs, startIndex: 0)
        rig.engine.currentTime = 50
        rig.coordinator.pause()
        #expect(!rig.coordinator.isPlaying)
        #expect(!rig.engine.isLoaded)
        #expect(rig.persistence.saved?.currentTime == 50)
        #expect(rig.persistence.saved?.wasPlaying == false)

        rig.coordinator.resume()
        #expect(rig.coordinator.isPlaying)
        #expect(rig.engine.playedSongIDs == ["s1", "s1"])
        #expect(rig.engine.seeks.last == 50)
    }

    @Test func sessionActivationIsRetried() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.session.activationFailuresRemaining = 3
        rig.coordinator.play(queue: songs, startIndex: 0)
        #expect(!rig.coordinator.isPlaying)
        // Retries back off 120, 240, 360 ms.
        #expect(await waitUntil(timeout: .seconds(3)) { rig.coordinator.isPlaying })
        #expect(rig.engine.playedSongIDs == ["s1"])
    }

    @Test func startFailsAfterFiveTries() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.session.activationFailuresRemaining = 99
        rig.coordinator.play(queue: songs, startIndex: 0)
        #expect(await waitUntil(timeout: .seconds(3)) { rig.coordinator.snapshot.preparationFailed })
        #expect(rig.session.activateCount == 6) // one up-front activation + five tries
        #expect(rig.coordinator.currentSong == songs[0])
    }

    @Test func interruptionFlowThroughSessionEvents() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.coordinator.play(queue: songs, startIndex: 0)
        rig.engine.currentTime = 70

        rig.session.emit(.interruptionBegan)
        #expect(await waitUntil { rig.coordinator.snapshot.isInterrupted })
        #expect(!rig.engine.isLoaded)
        #expect(rig.coordinator.snapshot.intent == .play)

        rig.session.emit(.interruptionEnded(shouldResume: true))
        #expect(await waitUntil { rig.coordinator.isPlaying })
        #expect(rig.engine.seeks.last == 70)
    }

    @Test func missedInterruptionEndRecoversOnPlay() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.coordinator.play(queue: songs, startIndex: 0)
        rig.engine.currentTime = 70
        rig.session.emit(.interruptionBegan)
        #expect(await waitUntil { rig.coordinator.snapshot.isInterrupted })

        rig.coordinator.togglePlayPause()
        #expect(await waitUntil { rig.coordinator.isPlaying })
        #expect(rig.engine.seeks.last == 70)
    }

    @Test func staleProbeDoesNotRecoverWhileAnotherAppHoldsAudio() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.session.staleInterruptionRecoverable = false
        rig.coordinator.play(queue: songs, startIndex: 0)
        rig.session.emit(.interruptionBegan)
        #expect(await waitUntil { rig.coordinator.snapshot.isInterrupted })
        rig.coordinator.resume()
        await settle()
        #expect(!rig.coordinator.isPlaying)
        #expect(rig.coordinator.snapshot.isInterrupted)

        rig.session.emit(.interruptionEnded(shouldResume: true))
        #expect(await waitUntil { rig.coordinator.isPlaying })
    }

    @Test func anotherAppKeepsTheAudio() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.coordinator.play(queue: songs, startIndex: 0)
        rig.session.resumeAllowed = false
        rig.session.emit(.interruptionBegan)
        #expect(await waitUntil { rig.coordinator.snapshot.isInterrupted })
        rig.session.emit(.interruptionEnded(shouldResume: false))
        #expect(await waitUntil { !rig.coordinator.snapshot.isInterrupted })
        #expect(!rig.coordinator.isPlaying)
        #expect(rig.coordinator.snapshot.intent == .pause)
        #expect(rig.engine.playedSongIDs == ["s1"])
    }

    @Test func unexpectedEngineRestartIsStopped() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.coordinator.play(queue: songs, startIndex: 0)
        rig.coordinator.pause()
        let stops = rig.engine.stopCount
        // SFBAudioEngine restarting itself after an interruption.
        rig.engine.isLoaded = true
        rig.engine.isRendering = true
        rig.engine.emit(.renderingChanged)
        #expect(await waitUntil { rig.engine.stopCount > stops })
        #expect(!rig.coordinator.isPlaying)
    }

    @Test func gaplessAdvanceThroughEngineEvents() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.media.cache("s2")
        rig.coordinator.play(queue: songs, startIndex: 0)
        #expect(rig.engine.enqueuedSongIDs == ["s2"])
        rig.engine.emit(.nowPlayingChanged(songID: "s2"))
        #expect(await waitUntil { rig.coordinator.currentSong == songs[1] })
        #expect(rig.coordinator.isPlaying)
        #expect(rig.media.recentlyPlayed == ["al", "al"])
        #expect(rig.engine.playedSongIDs == ["s1"])
    }

    @Test func remoteCommandsNeedASong() async {
        let rig = Rig()
        #expect(rig.remote.handler?(.play) == false)
        rig.media.cache("s1")
        rig.coordinator.play(queue: [songs[0]], startIndex: 0)
        #expect(rig.remote.handler?(.next) == false)
        #expect(rig.remote.handler?(.pause) == true)
        #expect(!rig.coordinator.isPlaying)
        #expect(rig.remote.handler?(.seek(30)) == true)
        #expect(rig.coordinator.snapshot.position == 30)
    }

    @Test func restoreDoesNotActivateTheSession() async {
        let rig = Rig()
        rig.media.albums["al"] = songs
        rig.persistence.saved = SavedPlaybackState(albumID: "al", songID: "s2", currentTime: 44, wasPlaying: true)
        rig.coordinator.restoreSavedPlayback()
        #expect(rig.coordinator.currentSong == songs[1])
        #expect(rig.coordinator.snapshot.position == 44)
        #expect(!rig.coordinator.isPlaying)
        #expect(rig.session.activateCount == 0)
        #expect(rig.engine.playedSongIDs.isEmpty)
    }

    @Test func carPlayConnectPreparesWarmWithoutAutoplay() async {
        let rig = Rig()
        rig.media.albums["al"] = songs
        rig.media.cache("s2")
        rig.persistence.saved = SavedPlaybackState(albumID: "al", songID: "s2", currentTime: 44, wasPlaying: false)
        rig.coordinator.carPlayConnected()
        #expect(rig.engine.playedSongIDs == ["s2"])
        #expect(rig.engine.isLoaded)
        #expect(!rig.engine.isRendering)
        #expect(!rig.coordinator.isPlaying)
        #expect(rig.engine.seeks.last == 44)
        #expect(rig.media.recentlyPlayed.isEmpty)
        #expect(rig.session.activateCount >= 1)
    }

    @Test func stopClearsNowPlayingAndPersistence() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.coordinator.play(queue: songs, startIndex: 0)
        rig.coordinator.stop()
        #expect(rig.coordinator.currentSong == nil)
        #expect(rig.persistence.saved == nil)
        #expect(rig.nowPlaying.updates.last?.song == nil)
        #expect(rig.session.deactivateCount == 1)
    }

    @Test func liveTimeComesFromTheEngineWhilePlaying() async {
        let rig = Rig()
        rig.media.cache("s1")
        rig.coordinator.play(queue: songs, startIndex: 0)
        rig.engine.currentTime = 12.5
        #expect(rig.coordinator.currentTime == 12.5)
        rig.coordinator.pause()
        rig.engine.currentTime = nil
        #expect(rig.coordinator.currentTime == 12.5)
    }

    @Test func snapshotStreamDeliversChanges() async {
        let rig = Rig()
        var iterator = rig.coordinator.snapshots.stream().makeAsyncIterator()
        rig.media.cache("s1")
        rig.coordinator.play(queue: songs, startIndex: 0)
        let first = await iterator.next()
        #expect(first?.currentSong == songs[0])
    }
}
