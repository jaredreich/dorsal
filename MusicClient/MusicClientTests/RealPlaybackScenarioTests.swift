import AVFoundation
import Dispatch
import Foundation
import MediaPlayer
import Testing
import UIKit
@testable import MusicClient

@MainActor
final class RealPlaybackStack {
    let root: URL
    let settings: AppSettings
    let musicService: MusicService
    let mediaStore: MediaStore
    let library: LibraryStore
    let engine: SFBPlaybackEngine
    let player: PlaybackCoordinator

    init(host: String, root: URL = TestEnvironment.temporaryDirectory(), settings: AppSettings? = nil,
         albums: [(Album, [Song])], cachedSongIDs: Set<String>, audio: URL,
         downloadGate: DispatchSemaphore? = nil) async throws {
        self.root = root
        let settings = settings ?? TestEnvironment.settings()
        self.settings = settings

        let audioData = try Data(contentsOf: audio)
        StubURLProtocol.register(host: host) { request in
            guard request.url?.path.hasPrefix("/audio/") == true else {
                return .init(statusCode: 404, body: Data())
            }
            downloadGate?.wait()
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
private let oldSongs = (1...3).map { (number: Int) in TestData.song("old\(number)", album: "old", track: number, duration: 6) }
private let newSongs = (1...3).map { (number: Int) in TestData.song("new\(number)", album: "new", track: number, duration: 6) }

extension RealEngineTests {
    private func makeStack(host: String, root: URL = TestEnvironment.temporaryDirectory(), settings: AppSettings? = nil,
                           cached: Set<String> = ["old1", "old2", "old3"],
                           downloadGate: DispatchSemaphore? = nil) async throws -> RealPlaybackStack {
        try await RealPlaybackStack(host: host, root: root, settings: settings,
                                    albums: [(oldAlbum, oldSongs), (newAlbum, newSongs)],
                                    cachedSongIDs: cached,
                                    audio: try Self.tone(seconds: 6, frequency: 330, name: "scenario"),
                                    downloadGate: downloadGate)
    }

    @Test func scenarioUncachedSelectionKeepsTheCurrentSongPlaying() async throws {
        let downloadGate = DispatchSemaphore(value: 0)
        let stack = try await makeStack(host: "scenario-select.test", downloadGate: downloadGate)
        defer {
            downloadGate.signal()
            stack.tearDown()
        }

        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitForEngine { stack.engine.isRendering })
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name)

        stack.player.play(queue: newSongs, startIndex: 0)
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(50))
            #expect(stack.engine.isRendering)
            #expect(stack.player.currentSong?.id == "old1")
            #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name)
        }
        downloadGate.signal()
        #expect(await Self.waitForEngine { stack.player.currentSong?.id == "new1" && stack.engine.isRendering })
        #expect(RealPlaybackStack.nowPlayingTitle == newSongs[0].name)
        let start = stack.engine.currentTime ?? 0
        try await Task.sleep(for: .milliseconds(300))
        #expect((stack.engine.currentTime ?? 0) > start, "the new song is actually rendering")
    }

    @Test func scenarioUncachedNextKeepsTheCurrentSongPlaying() async throws {
        let settings = TestEnvironment.settings()
        settings.prefetchNextSong = false
        let downloadGate = DispatchSemaphore(value: 0)
        let stack = try await makeStack(host: "scenario-next-pending.test", settings: settings, cached: ["old1"],
                                        downloadGate: downloadGate)
        defer {
            downloadGate.signal()
            stack.tearDown()
        }

        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitForEngine { stack.engine.isRendering })

        stack.player.playNext()
        for _ in 0..<3 {
            try await Task.sleep(for: .milliseconds(50))
            #expect(stack.engine.isRendering)
            #expect(stack.player.currentSong?.id == "old1")
            #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name)
        }
        downloadGate.signal()
        #expect(await Self.waitForEngine {
            stack.player.currentSong?.id == "old2" && stack.engine.isRendering && stack.player.isPlaying
        })
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[1].name)
    }

    @Test func scenarioCarOffThenReconnectPreparesThenResumes() async throws {
        let stack = try await makeStack(host: "scenario-reconnect.test")
        defer { stack.tearDown() }

        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitForEngine { (stack.engine.currentTime ?? 0) > 1 })

        RealPlaybackStack.postRouteChange(.oldDeviceUnavailable)
        #expect(await Self.waitForEngine { !stack.player.isPlaying })
        #expect(!stack.engine.isRendering)
        let pausedAt = stack.player.currentTime
        #expect(pausedAt > 1)
        RealPlaybackStack.postEnterBackground()
        #expect(await Self.waitForEngine { !stack.engine.isLoaded })

        stack.player.carPlayConnected()
        #expect(await Self.waitForEngine { stack.engine.isLoaded && stack.player.snapshot.isPrepared })
        #expect(!stack.engine.isRendering, "connecting doesn't autoplay")
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name, "Now Playing shows the song")
        #expect(abs((RealPlaybackStack.nowPlayingElapsed ?? 0) - pausedAt) < 0.5)

        stack.player.resume()
        #expect(await Self.waitForEngine { stack.engine.isRendering })
        #expect(abs(stack.player.currentTime - pausedAt) < 0.5, "resumes where it paused")
        #expect(CarPlaySongTap.evaluate(songID: "old1", snapshot: stack.player.snapshot) == .showNowPlaying)
    }

    @Test func scenarioCarOffMissedInterruptionEndRecoversOnPlay() async throws {
        let stack = try await makeStack(host: "scenario-stale-interruption.test")
        defer { stack.tearDown() }

        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitForEngine { (stack.engine.currentTime ?? 0) > 1 })

        RealPlaybackStack.postRouteChange(.oldDeviceUnavailable)
        #expect(await Self.waitForEngine { !stack.player.isPlaying })
        let pausedAt = stack.player.currentTime
        RealPlaybackStack.postEnterBackground()
        #expect(await Self.waitForEngine { !stack.engine.isLoaded })
        RealPlaybackStack.postInterruptionBegan()
        #expect(await Self.waitForEngine { stack.player.snapshot.isInterrupted })

        stack.player.carPlayConnected()
        #expect(await Self.waitForEngine { stack.engine.isLoaded && stack.player.snapshot.isPrepared })
        #expect(!stack.engine.isRendering, "connecting doesn't autoplay")

        stack.player.resume()
        #expect(await Self.waitForEngine { stack.engine.isRendering && stack.player.isPlaying })
        #expect(abs(stack.player.currentTime - pausedAt) < 0.5)
    }

    @Test func scenarioColdCarPlayLaunchRestoresAndPlaysTheSavedSong() async throws {
        let root = TestEnvironment.temporaryDirectory()
        let settings = TestEnvironment.settings()
        let first = try await makeStack(host: "scenario-cold-1.test", root: root, settings: settings)
        first.player.play(queue: oldSongs, startIndex: 1)
        #expect(await Self.waitForEngine { (first.engine.currentTime ?? 0) > 1 })
        first.player.pause()
        let savedAt = first.player.currentTime
        first.engine.stop()

        let second = try await makeStack(host: "scenario-cold-2.test", root: root, settings: settings)
        defer { second.tearDown() }
        #expect(second.player.currentSong == nil)
        second.player.carPlayConnected()
        #expect(second.player.currentSong?.id == "old2", "the saved song is restored without the phone UI")
        #expect(await Self.waitForEngine { second.engine.isLoaded && second.player.snapshot.isPrepared })
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[1].name)

        #expect(CarPlaySongTap.evaluate(songID: "old2", snapshot: second.player.snapshot) == .resumeAndShowNowPlaying)
        second.player.resume()
        #expect(await Self.waitForEngine { second.engine.isRendering })
        #expect(abs(second.player.currentTime - savedAt) < 0.5)
    }

    @Test func scenarioInterruptionResumes() async throws {
        let stack = try await makeStack(host: "scenario-interruption.test")
        defer { stack.tearDown() }
        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitForEngine { (stack.engine.currentTime ?? 0) > 0.5 })

        RealPlaybackStack.postInterruptionBegan()
        #expect(await Self.waitForEngine { !stack.engine.isRendering && stack.player.snapshot.isInterrupted })
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name, "Now Playing keeps the song")
        let interruptedAt = stack.player.currentTime

        RealPlaybackStack.postInterruptionEnded(shouldResume: true)
        #expect(await Self.waitForEngine { stack.engine.isRendering })
        #expect(abs(stack.player.currentTime - interruptedAt) < 0.5)
    }

    @Test func scenarioWarmEngineSurvivesBackgroundAfterConnect() async throws {
        let stack = try await makeStack(host: "scenario-warm.test")
        defer { stack.tearDown() }
        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitForEngine { (stack.engine.currentTime ?? 0) > 0.5 })
        stack.player.pause()
        #expect(await Self.waitForEngine { !stack.engine.isLoaded })

        stack.player.carPlayConnected()
        #expect(await Self.waitForEngine { stack.engine.isLoaded && stack.player.snapshot.isPrepared })
        RealPlaybackStack.postEnterBackground()
        stack.player.send(.engineConfigurationChanged)
        try await Task.sleep(for: .milliseconds(300))
        #expect(stack.engine.isLoaded, "the warm engine stays loaded")
        #expect(!stack.engine.isRendering)
        #expect(RealPlaybackStack.nowPlayingTitle == oldSongs[0].name)

        stack.player.resume()
        #expect(await Self.waitForEngine { stack.engine.isRendering })

        stack.player.carPlayDisconnected()
        #expect(stack.engine.isRendering)
    }

    @Test func scenarioCarPlayConnectWhilePlayingKeepsPlaying() async throws {
        let stack = try await makeStack(host: "scenario-connect-playing.test")
        defer { stack.tearDown() }
        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitForEngine { stack.engine.isRendering })
        stack.player.carPlayConnected()
        try await Task.sleep(for: .milliseconds(300))
        #expect(stack.engine.isRendering)
        #expect(stack.player.isPlaying)
    }

    @Test func scenarioNextIntoAnUncachedSongThenBack() async throws {
        let stack = try await makeStack(host: "scenario-next.test", cached: ["old1"])
        defer { stack.tearDown() }
        stack.player.play(queue: oldSongs, startIndex: 0)
        #expect(await Self.waitForEngine { stack.engine.isRendering })
        stack.player.playNext()
        #expect(stack.player.currentSong?.id == "old1")
        #expect(await Self.waitForEngine {
            stack.player.currentSong?.id == "old2" && stack.engine.isRendering && stack.player.isPlaying
        })
        stack.player.playPrevious()
        #expect(await Self.waitForEngine { stack.player.currentSong?.id == "old1" && stack.player.isPlaying })
        #expect(stack.engine.isRendering)
    }
}
