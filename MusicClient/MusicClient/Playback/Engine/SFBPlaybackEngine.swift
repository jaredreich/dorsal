import AVFoundation
import Foundation
import os
@preconcurrency import SFBAudioEngine

/// `PlaybackEngine` backed by SFBAudioEngine. SFBAudioEngine reconfigures and
/// restarts its AVAudioEngine after interruptions and configuration changes;
/// report those as events and let the coordinator stop rendering it didn't request.
/// Delegate callbacks are serialized through one AsyncStream.
@MainActor
final class SFBPlaybackEngine: NSObject, PlaybackEngine {
    let events: AsyncStream<EngineEvent>
    private let continuation: AsyncStream<EngineEvent>.Continuation

    private let player = AudioPlayer()
    nonisolated private let equalizerNode: UncheckedSendable<AVAudioUnitEQ>
    nonisolated private let songIDs = OSAllocatedUnfairLock(initialState: [ObjectIdentifier: String]())

    init(equalizerNode: AVAudioUnitEQ) {
        self.equalizerNode = UncheckedSendable(equalizerNode)
        (events, continuation) = AsyncStream<EngineEvent>.makeStream()
        super.init()
        player.delegate = self
        let player = player
        player.modifyProcessingGraph { engine in
            engine.attach(equalizerNode)
            let format = player.sourceNode.outputFormat(forBus: 0)
            engine.connect(player.sourceNode, to: equalizerNode, format: format)
            engine.connect(equalizerNode, to: player.mainMixerNode, format: format)
        }
    }

    var currentTime: TimeInterval? { player.currentTime }
    var duration: TimeInterval? { player.totalTime }
    var isRendering: Bool { player.isPlaying }
    var isLoaded: Bool { player.playbackState != .stopped }

    func play(url: URL, songID: String, startAt: TimeInterval?) throws {
        let decoder = try makeDecoder(url: url, songID: songID)
        // Position first; SFBAudioEngine otherwise starts an enqueued decoder from its frame.
        let positioned = startAt.map { position(decoder, at: $0) } ?? true
        try player.play(decoder)
        if !positioned, let startAt {
            player.seek(time: startAt)
        }
    }

    private func position(_ decoder: AudioDecoder, at seconds: TimeInterval) -> Bool {
        guard seconds > 0 else { return true }
        do {
            if !decoder.isOpen {
                try decoder.open()
            }
            guard decoder.supportsSeeking else { return false }
            let frame = AVAudioFramePosition(seconds * decoder.processingFormat.sampleRate)
            guard frame < decoder.length else { return false }
            try decoder.seek(to: frame)
            return true
        } catch {
            Log.playback.error("Positioning the decoder failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func enqueue(url: URL, songID: String) throws {
        let decoder = try makeDecoder(url: url, songID: songID)
        try player.enqueue(decoder)
    }

    func clearEnqueued() {
        player.clearQueue()
    }

    func pause() {
        player.pause()
    }

    func resume() -> Bool {
        do {
            try player.play()
            return true
        } catch {
            Log.playback.error("Resuming playback failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func stop() {
        player.stop()
        player.clearQueue()
        songIDs.withLock { $0.removeAll() }
    }

    @discardableResult
    func seek(to time: TimeInterval) -> Bool {
        player.seek(time: time)
    }

    private func makeDecoder(url: URL, songID: String) throws -> AudioDecoder {
        let decoder = try AudioDecoder(url: url, decoderName: .coreAudio)
        let decoderID = ObjectIdentifier(decoder)
        songIDs.withLock { $0[decoderID] = songID }
        return decoder
    }
}

extension SFBPlaybackEngine: AudioPlayer.Delegate {
    nonisolated func audioPlayer(_ audioPlayer: AudioPlayer, playbackStateChanged playbackState: AudioPlayer.PlaybackState) {
        continuation.yield(.renderingChanged)
    }

    nonisolated func audioPlayer(_ audioPlayer: AudioPlayer, audioEngineConfigurationChange userInfo: [AnyHashable: Any]?) {
        continuation.yield(.configurationChanged)
    }

    nonisolated func audioPlayer(_ audioPlayer: AudioPlayer, audioSessionInterruption userInfo: [AnyHashable: Any]?) {
        // The coordinator resolves interruptions itself after other audio clears.
        audioPlayer.pause()
    }

    nonisolated func audioPlayer(_ audioPlayer: AudioPlayer, nowPlayingChanged nowPlaying: (any PCMDecoding)?) {
        let decoderID = nowPlaying.map { ObjectIdentifier($0 as AnyObject) }
        let songID = decoderID.flatMap { id in songIDs.withLock { $0[id] } }
        continuation.yield(.nowPlayingChanged(songID: songID))
    }

    nonisolated func audioPlayerEndOfAudio(_ audioPlayer: AudioPlayer) {
        continuation.yield(.endOfAudio)
    }

    nonisolated func audioPlayer(_ audioPlayer: AudioPlayer, reconfigureProcessingGraph engine: AVAudioEngine, with format: AVAudioFormat) -> AVAudioNode {
        let node = equalizerNode.value
        engine.connect(node, to: audioPlayer.mainMixerNode, format: format)
        return node
    }

    nonisolated func audioPlayer(_ audioPlayer: AudioPlayer, encounteredError error: any Error) {
        Log.playback.error("Audio engine error: \(error.localizedDescription, privacy: .public)")
    }
}
