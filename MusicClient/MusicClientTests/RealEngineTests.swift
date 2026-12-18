import AVFoundation
import Foundation
import Testing
@testable import MusicClient

/// Exercises the real SFBAudioEngine adapter with generated audio files, in
/// the simulator. Timings here are simulator timings, not device timings.
@MainActor
@Suite(.serialized)
struct RealEngineTests {
    static func tone(seconds: Double, frequency: Double, name: String) throws -> URL {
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
        return url
    }

    static func activateSession() throws {
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try AVAudioSession.sharedInstance().setActive(true)
    }

    static func waitUntil(timeout: Duration = .seconds(3), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    @Test func startsAtTheSeekPositionPausesAndStops() async throws {
        try Self.activateSession()
        let engine = SFBPlaybackEngine(equalizerNode: AVAudioUnitEQ(numberOfBands: 10))
        let url = try Self.tone(seconds: 6, frequency: 440, name: "seek")

        try engine.play(url: url, songID: "a", startAt: 3)
        #expect(await Self.waitUntil { engine.isRendering && (engine.currentTime ?? 0) >= 3 })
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

        #expect(await Self.waitUntil { recorder.events.contains(.nowPlayingChanged(songID: "second")) })
        #expect(await Self.waitUntil { recorder.events.contains(.endOfAudio) })
        let advances = recorder.events.compactMap { event -> String? in
            if case .nowPlayingChanged(let songID) = event { return songID }
            return nil
        }
        #expect(advances.starts(with: ["first", "second"]))
        engine.stop()
    }

    /// The resume path rebuilds the engine (stop on pause, then open the file
    /// positioned at the saved time). Measures it against the plan's targets.
    /// Time is measured until the position advances, i.e. audio is rendering.
    @Test func startAndResumeLatency() async throws {
        try Self.activateSession()
        let engine = SFBPlaybackEngine(equalizerNode: AVAudioUnitEQ(numberOfBands: 10))
        let url = try Self.tone(seconds: 10, frequency: 440, name: "latency")

        func timeToAudio(seekTo seconds: TimeInterval?) async throws -> Duration {
            let start = ContinuousClock.now
            try engine.play(url: url, songID: "a", startAt: seconds)
            let target = seconds ?? 0
            #expect(await Self.waitUntil { engine.isRendering && (engine.currentTime ?? -1) > target })
            return ContinuousClock.now - start
        }

        let firstStart = try await timeToAudio(seekTo: nil)
        var resumes: [Duration] = []
        for _ in 0..<5 {
            // A user pause: the coordinator pauses and stops the engine, and
            // play comes some time later.
            try? await Task.sleep(for: .milliseconds(200))
            engine.pause()
            engine.stop()
            try? await Task.sleep(for: .milliseconds(300))
            resumes.append(try await timeToAudio(seekTo: 4))
        }
        engine.stop()
        let worstResume = resumes.max()!
        let report = "simulator: first start \(firstStart), resume (rebuild, positioned decoder) worst of 5 \(worstResume), all \(resumes)\n"
        try? Data(report.utf8).write(to: URL(fileURLWithPath: "/tmp/musicclient-latency.txt"))
        // The device target is 100 ms; the simulator measures 70–95 ms with
        // noise, so this guards against regressions without flaking.
        #expect(worstResume < .milliseconds(200))
        #expect(firstStart < .milliseconds(200))
    }
}

@MainActor
final class EventRecorder {
    var events: [EngineEvent] = []
}
