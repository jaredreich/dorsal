import AVFoundation
import Foundation
import MediaPlayer
import Testing
import UIKit
@testable import MusicClient

/// The app's real playback stack — SFBAudioEngine, AVAudioSession, the system
/// Now Playing info center, the library, the downloader and the media store —
/// wired like AppEnvironment wires it. Only the network is stubbed (audio is
/// served by StubURLProtocol, optionally slowly). Scenarios drive it with the
/// notifications iOS posts (route changes, interruptions, background) and the
/// same calls CarPlay makes.
///
/// Not covered: the car route itself (the simulator has no car audio port),
/// background URLSession transfers, and the process being suspended or killed
/// (approximated by building a second stack on the same storage).
@MainActor
final class RealPlaybackStack {
    let root: URL
    let settings: AppSettings
    let musicService: MusicService
    let mediaStore: MediaStore
    let library: LibraryStore
    let engine: SFBPlaybackEngine
    let player: PlaybackCoordinator

    /// `albums` are written as cached metadata; `cachedSongIDs` get audio
    /// files on disk; every other song downloads from `host` after `downloadDelay`.
    init(host: String, root: URL = TestEnvironment.temporaryDirectory(), settings: AppSettings? = nil,
         albums: [(Album, [Song])], cachedSongIDs: Set<String>, audio: URL, downloadDelay: TimeInterval = 0.8) async throws {
        self.root = root
        let settings = settings ?? TestEnvironment.settings()
        self.settings = settings

        let audioData = try Data(contentsOf: audio)
        StubURLProtocol.register(host: host) { request in
            guard request.url?.path.hasPrefix("/audio/") == true else {
                return .init(statusCode: 404, body: Data())
            }
            Thread.sleep(forTimeInterval: downloadDelay)
            return .init(body: audioData, headers: ["Content-Type": "audio/wav"])
        }

        let source = FakeSource()
        source.albums = albums.map(\.0)
        source.songs = albums.flatMap(\.1)
        musicService = MusicService(sources: [.jellyfin: source], settings: settings)
        let session = try await musicService.authenticate(sourceType: .jellyfin, serverAddress: "http://\(host)", username: "u", password: "p")
        musicService.activate(Account(id: UUID(), sourceType: .jellyfin, serverURL: session.serverURL, serverID: nil,
                                      userID: session.userID, username: "u", lastUsedAt: Date()), session: session)

        mediaStore = MediaStore(rootDirectory: root)
        for (album, songs) in albums {
            try mediaStore.saveAlbumMetadata(AlbumMetadata(album: album, songs: songs))
            for song in songs where cachedSongIDs.contains(song.id) {
                let destination = mediaStore.destinationURL(songID: song.id, fileExtension: "wav")
                try? FileManager.default.removeItem(at: destination)
                try FileManager.default.copyItem(at: audio, to: destination)
                mediaStore.registerCachedFile(destination, songID: song.id)
            }
        }
        let libraryIndex = LibraryIndex(storageDirectory: root)
        libraryIndex.replaceAlbums(albums.map(\.0))
        let artworkLoader = ArtworkLoader(mediaStore: mediaStore, musicService: musicService, urlSession: StubURLProtocol.makeSession())
        let downloader = Downloader(musicService: musicService, mediaStore: mediaStore,
                                    configuration: TestEnvironment.ephemeralStubConfiguration())
        library = LibraryStore(musicService: musicService, mediaStore: mediaStore, downloader: downloader,
                               artworkLoader: artworkLoader, libraryIndex: libraryIndex, settings: settings)
        engine = SFBPlaybackEngine(equalizerNode: AVAudioUnitEQ(numberOfBands: 10))
        player = PlaybackCoordinator(
            engine: engine,
            session: AudioSessionController(),
            media: library,
            nowPlaying: NowPlayingController(artworkLoader: artworkLoader),
            remoteCommands: RemoteCommandController(),
            persistence: PlaybackPersistence(settings: settings),
            settings: settings,
            lifecycleEvents: AppLifecycleMonitor().events
        )
    }

    // MARK: - What the system does

    static func postRouteChange(_ reason: AVAudioSession.RouteChangeReason) {
        NotificationCenter.default.post(name: AVAudioSession.routeChangeNotification, object: nil,
                                        userInfo: [AVAudioSessionRouteChangeReasonKey: reason.rawValue])
    }

    static func postInterruptionBegan() {
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                                        userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
    }

    static func postInterruptionEnded(shouldResume: Bool) {
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                                        userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
                                                   AVAudioSessionInterruptionOptionKey: shouldResume ? AVAudioSession.InterruptionOptions.shouldResume.rawValue : 0])
    }

    static func postEnterBackground() {
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    static var nowPlayingTitle: String? {
        MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyTitle] as? String
    }

    static var nowPlayingElapsed: TimeInterval? {
        MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? TimeInterval
    }

    func tearDown() {
        player.stop()
    }
}

private let oldAlbum = TestData.album("old")
private let newAlbum = TestData.album("new")
private let oldSongs = (1...3).map { (number: Int) in TestData.song("old\(number)", album: "old", track: number, duration: 20) }
private let newSongs = (1...3).map { (number: Int) in TestData.song("new\(number)", album: "new", track: number, duration: 20) }

extension RealEngineTests {
    private func makeStack(host: String, root: URL = TestEnvironment.temporaryDirectory(), settings: AppSettings? = nil,
                           cached: Set<String> = ["old1", "old2", "old3"]) async throws -> RealPlaybackStack {
        try await RealPlaybackStack(host: host, root: root, settings: settings,
                                    albums: [(oldAlbum, oldSongs), (newAlbum, newSongs)],
                                    cachedSongIDs: cached,
                                    audio: try Self.tone(seconds: 20, frequency: 330, name: "scenario-\(host)"))
    }

    /// Tapping a song that has to download while another plays.
    @Test func scenarioUncachedSelectionKeepsTheCurrentSongPlaying() async throws {
        let stack = try await makeStack(host: "scenario-select.test")
        defer { stack.tearDown() }

        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitUntil { stack.engine.isRendering })
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name)

        stack.player.play(queue: newSongs, startIndex: 0)
        // The download takes 0.8 s; meanwhile the current song keeps playing
        // and stays on Now Playing.
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(100))
            #expect(stack.engine.isRendering)
            #expect(stack.player.currentSong?.id == "old1")
            #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name)
        }
        #expect(await Self.waitUntil(timeout: .seconds(5)) { stack.player.currentSong?.id == "new1" && stack.engine.isRendering })
        #expect(RealPlaybackStack.nowPlayingTitle == newSongs[0].name)
        let start = stack.engine.currentTime ?? 0
        try await Task.sleep(for: .milliseconds(300))
        #expect((stack.engine.currentTime ?? 0) > start, "the new song is actually rendering")
    }

    @Test func scenarioUncachedNextKeepsTheCurrentSongPlaying() async throws {
        let settings = TestEnvironment.settings()
        settings.prefetchNextSong = false
        let stack = try await makeStack(host: "scenario-next-pending.test", settings: settings, cached: ["old1"])
        defer { stack.tearDown() }

        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitUntil { stack.engine.isRendering })

        stack.player.playNext()
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(100))
            #expect(stack.engine.isRendering)
            #expect(stack.player.currentSong?.id == "old1")
            #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name)
        }
        #expect(await Self.waitUntil(timeout: .seconds(5)) {
            stack.player.currentSong?.id == "old2" && stack.engine.isRendering && stack.player.isPlaying
        })
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[1].name)
    }

    /// The car turns off (its audio route disappears; the app goes to the
    /// background), then comes back and CarPlay connects again.
    @Test func scenarioCarOffThenReconnectPreparesThenResumes() async throws {
        let stack = try await makeStack(host: "scenario-reconnect.test")
        defer { stack.tearDown() }

        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitUntil { (stack.engine.currentTime ?? 0) > 1 })

        RealPlaybackStack.postRouteChange(.oldDeviceUnavailable)
        #expect(await Self.waitUntil { !stack.player.isPlaying })
        #expect(!stack.engine.isRendering)
        let pausedAt = stack.player.currentTime
        #expect(pausedAt > 1)
        RealPlaybackStack.postEnterBackground()
        #expect(await Self.waitUntil { !stack.engine.isLoaded })

        // The car is back.
        stack.player.carPlayConnected()
        #expect(await Self.waitUntil { stack.engine.isLoaded && stack.player.snapshot.isPrepared })
        #expect(!stack.engine.isRendering, "connecting doesn't autoplay")
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name, "Now Playing shows the song")
        #expect(abs((RealPlaybackStack.nowPlayingElapsed ?? 0) - pausedAt) < 0.5)

        // The car (or the user) presses play.
        stack.player.resume()
        #expect(await Self.waitUntil { stack.engine.isRendering })
        #expect(abs(stack.player.currentTime - pausedAt) < 0.5, "resumes where it paused")
        #expect(CarPlaySongTap.evaluate(songID: "old1", snapshot: stack.player.snapshot) == .showNowPlaying)
    }

    /// The app was suspended before the interruption's ended notification
    /// arrived. Connecting CarPlay and asking to play must not stay blocked.
    @Test func scenarioCarOffMissedInterruptionEndRecoversOnPlay() async throws {
        let stack = try await makeStack(host: "scenario-stale-interruption.test")
        defer { stack.tearDown() }

        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitUntil { (stack.engine.currentTime ?? 0) > 1 })

        RealPlaybackStack.postRouteChange(.oldDeviceUnavailable)
        #expect(await Self.waitUntil { !stack.player.isPlaying })
        let pausedAt = stack.player.currentTime
        RealPlaybackStack.postEnterBackground()
        #expect(await Self.waitUntil { !stack.engine.isLoaded })
        RealPlaybackStack.postInterruptionBegan()
        #expect(await Self.waitUntil { stack.player.snapshot.isInterrupted })

        stack.player.carPlayConnected()
        #expect(await Self.waitUntil { stack.engine.isLoaded && stack.player.snapshot.isPrepared })
        #expect(!stack.engine.isRendering, "connecting doesn't autoplay")

        stack.player.resume()
        #expect(await Self.waitUntil { stack.engine.isRendering && stack.player.isPlaying })
        #expect(abs(stack.player.currentTime - pausedAt) < 0.5)
    }

    /// The app was killed while the car was off; CarPlay launches it.
    @Test func scenarioColdCarPlayLaunchRestoresAndPlaysTheSavedSong() async throws {
        let root = TestEnvironment.temporaryDirectory()
        let settings = TestEnvironment.settings()
        let first = try await makeStack(host: "scenario-cold-1.test", root: root, settings: settings)
        first.player.play(queue: oldSongs, startIndex: 1)
        #expect(await Self.waitUntil { (first.engine.currentTime ?? 0) > 1 })
        first.player.pause()
        let savedAt = first.player.currentTime
        // The process dies: nothing else runs. (Stopping only the engine keeps
        // what was saved.)
        first.engine.stop()

        let second = try await makeStack(host: "scenario-cold-2.test", root: root, settings: settings)
        defer { second.tearDown() }
        #expect(second.player.currentSong == nil)
        second.player.carPlayConnected()
        #expect(second.player.currentSong?.id == "old2", "the saved song is restored without the phone UI")
        #expect(await Self.waitUntil { second.engine.isLoaded && second.player.snapshot.isPrepared })
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[1].name)

        // Tapping the restored song in CarPlay plays it.
        #expect(CarPlaySongTap.evaluate(songID: "old2", snapshot: second.player.snapshot) == .resumeAndShowNowPlaying)
        second.player.resume()
        #expect(await Self.waitUntil { second.engine.isRendering })
        #expect(abs(second.player.currentTime - savedAt) < 0.5)
    }

    /// A call or Siri interrupts playback and ends with "should resume".
    @Test func scenarioInterruptionResumes() async throws {
        let stack = try await makeStack(host: "scenario-interruption.test")
        defer { stack.tearDown() }
        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitUntil { (stack.engine.currentTime ?? 0) > 0.5 })

        RealPlaybackStack.postInterruptionBegan()
        // SFBAudioEngine reacts to the notification synchronously; the
        // coordinator hears about it through its session event stream.
        #expect(await Self.waitUntil { !stack.engine.isRendering && stack.player.snapshot.isInterrupted })
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name, "Now Playing keeps the song")
        let interruptedAt = stack.player.currentTime

        RealPlaybackStack.postInterruptionEnded(shouldResume: true)
        #expect(await Self.waitUntil { stack.engine.isRendering })
        #expect(abs(stack.player.currentTime - interruptedAt) < 0.5)
    }

    /// After CarPlay connects, the phone locking (the app going to the
    /// background) and the engine reconfiguring for the car's route must not
    /// unload the paused song: CarPlay shows Now Playing only for the app
    /// holding audio.
    @Test func scenarioWarmEngineSurvivesBackgroundAfterConnect() async throws {
        let stack = try await makeStack(host: "scenario-warm.test")
        defer { stack.tearDown() }
        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitUntil { (stack.engine.currentTime ?? 0) > 0.5 })
        stack.player.pause()
        #expect(await Self.waitUntil { !stack.engine.isLoaded })

        stack.player.carPlayConnected()
        #expect(await Self.waitUntil { stack.engine.isLoaded && stack.player.snapshot.isPrepared })
        RealPlaybackStack.postEnterBackground()
        stack.player.send(.engineConfigurationChanged)
        try await Task.sleep(for: .milliseconds(300))
        #expect(stack.engine.isLoaded, "the warm engine stays loaded")
        #expect(!stack.engine.isRendering)
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name)

        // Play from the car starts it.
        stack.player.resume()
        #expect(await Self.waitUntil { stack.engine.isRendering })

        // Disconnecting releases a warm engine (here it's playing, so nothing changes).
        stack.player.carPlayDisconnected()
        #expect(stack.engine.isRendering)
    }

    /// CarPlay connecting while the phone is already playing doesn't interrupt it.
    @Test func scenarioCarPlayConnectWhilePlayingKeepsPlaying() async throws {
        let stack = try await makeStack(host: "scenario-connect-playing.test")
        defer { stack.tearDown() }
        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitUntil { stack.engine.isRendering })
        stack.player.carPlayConnected()
        try await Task.sleep(for: .milliseconds(300))
        #expect(stack.engine.isRendering)
        #expect(stack.player.isPlaying)
    }

    /// Next and previous across cached and uncached songs.
    @Test func scenarioNextIntoAnUncachedSongThenBack() async throws {
        let stack = try await makeStack(host: "scenario-next.test", cached: ["old1"])
        defer { stack.tearDown() }
        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitUntil { stack.engine.isRendering })
        stack.player.playNext()
        #expect(stack.player.currentSong?.id == "old1")
        #expect(await Self.waitUntil(timeout: .seconds(5)) {
            stack.player.currentSong?.id == "old2" && stack.engine.isRendering && stack.player.isPlaying
        })
        stack.player.playPrevious()
        #expect(await Self.waitUntil { stack.player.currentSong?.id == "old1" && stack.player.isPlaying })
        #expect(stack.engine.isRendering)
    }
}
