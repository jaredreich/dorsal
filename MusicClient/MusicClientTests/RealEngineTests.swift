import AVFoundation
import Foundation
import Testing
@testable import MusicClient

@MainActor
@Suite(.serialized, .tags(.realAudio))
struct RealEngineTests {
    private static var toneURLs: [String: URL] = [:]

    static func tone(seconds: Double, frequency: Double, name: String) throws -> URL {
        let key = "\(name)-\(seconds)-\(frequency)"
        if let cached = toneURLs[key] {
            return cached
        }
        let url = TestEnvironment.temporaryDirectory().appendingPathComponent("\(name).wav")
        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
        ])
        let frames = AVAudioFrameCount(seconds * 44_100)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for channel in 0..<2 {
            let samples = buffer.floatChannelData![channel]
            for frame in 0..<Int(frames) {
                samples[frame] = Float(sin(2 * .pi * frequency * Double(frame) / 44_100) * 0.05)
            }
        }
        try file.write(from: buffer)
        toneURLs[key] = url
        return url
    }

    static func activateSession() throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try AVAudioSession.sharedInstance().setActive(true)
    }

    static func waitForEngine(_ condition: @escaping @MainActor () -> Bool) async -> Bool {
        await TestWait.until(timeout: .seconds(10), condition)
    }

    @Test func startsAtTheSeekPositionPausesAndStops() async throws {
        try Self.activateSession()
        let engine = SFBPlaybackEngine(equalizerNode: AVAudioUnitEQ(numberOfBands: 10))
        let url = try Self.tone(seconds: 6, frequency: 440, name: "seek")

        try engine.play(url: url, songID: "a", startAt: 3)
        #expect(await Self.waitForEngine { engine.isRendering && (engine.currentTime ?? 0) >= 3 })
        let position = try #require(engine.currentTime)
        #expect(position >= 3 && position < 4)
        #expect(abs((engine.duration ?? 0) - 6) < 0.05)

        engine.pause()
        #expect(!engine.isRendering)
        #expect(engine.isLoaded)

        engine.stop()
        #expect(!engine.isLoaded)
        #expect(!engine.isRendering)
    }

    @Test func reportsGaplessAdvanceAndEndOfAudio() async throws {
        try Self.activateSession()
        let engine = SFBPlaybackEngine(equalizerNode: AVAudioUnitEQ(numberOfBands: 10))
        let first = try Self.tone(seconds: 0.6, frequency: 440, name: "first")
        let second = try Self.tone(seconds: 0.6, frequency: 660, name: "second")
        let recorder = EventRecorder()
        let stream = engine.events
        let listener = Task { for await event in stream { recorder.events.append(event) } }
        defer { listener.cancel() }

        try engine.play(url: first, songID: "first", startAt: nil)
        try engine.enqueue(url: second, songID: "second")

        #expect(await Self.waitForEngine { recorder.events.contains(.nowPlayingChanged(songID: "second")) })
        #expect(await Self.waitForEngine { recorder.events.contains(.endOfAudio) })
        let advances = recorder.events.compactMap { event -> String? in
            if case .nowPlayingChanged(let songID) = event { return songID }
            return nil
        }
        #expect(advances.starts(with: ["first", "second"]))
        engine.stop()
    }

    @Test func pausesAndResumesWithoutRebuilding() async throws {
        try Self.activateSession()
        let engine = SFBPlaybackEngine(equalizerNode: AVAudioUnitEQ(numberOfBands: 10))
        let url = try Self.tone(seconds: 4, frequency: 440, name: "resume")

        try engine.play(url: url, songID: "a", startAt: nil)
        #expect(await Self.waitForEngine { engine.isRendering && (engine.currentTime ?? 0) > 0.1 })
        engine.pause()
        #expect(await Self.waitForEngine { !engine.isRendering })
        #expect(engine.isLoaded)
        let pausedAt = engine.currentTime ?? 0

        #expect(engine.resume())
        #expect(await Self.waitForEngine { engine.isRendering && (engine.currentTime ?? 0) > pausedAt })

        engine.stop()
        #expect(!engine.isLoaded)
    }

    @Test func startsAndResumesRepeatedly() async throws {
        try Self.activateSession()
        let engine = SFBPlaybackEngine(equalizerNode: AVAudioUnitEQ(numberOfBands: 10))
        let url = try Self.tone(seconds: 8, frequency: 440, name: "latency")

        func play(seekTo seconds: TimeInterval?) async throws {
            try engine.play(url: url, songID: "a", startAt: seconds)
            let target = seconds ?? 0
            #expect(await Self.waitForEngine { engine.isRendering && (engine.currentTime ?? -1) > target })
        }

        try await play(seekTo: nil)
        for _ in 0..<5 {
            #expect(await Self.waitForEngine { engine.isRendering && (engine.currentTime ?? 0) > 0 })
            engine.pause()
            engine.stop()
            #expect(await Self.waitForEngine { !engine.isLoaded })
            try await play(seekTo: 4)
        }
        engine.stop()
    }
}

@MainActor
final class EventRecorder {
    var events: [EngineEvent] = []
}

extension Tag {
    @Tag static var realAudio: Self
}
