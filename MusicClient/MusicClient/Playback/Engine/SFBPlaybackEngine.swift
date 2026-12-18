import AVFoundation
import Foundation
import os
// SFBAudioEngine predates Sendable annotations; this adapter is the only
// place its types cross isolation boundaries.
@preconcurrency import SFBAudioEngine

/// `PlaybackEngine` backed by SFBAudioEngine. The only file that imports it.
///
/// SFBAudioEngine handles some audio session events itself: after an
/// interruption that ends with "should resume", and after a configuration
/// change, it restarts its AVAudioEngine and restores its own playing state.
/// This adapter reports those as ordinary `renderingChanged` /
/// `configurationChanged` events and lets the coordinator decide; the
/// coordinator stops any rendering it didn't ask for. Delegate callbacks
/// arrive on SFBAudioEngine's threads and are forwarded in order through one
/// AsyncStream.
@MainActor
final class SFBPlaybackEngine: NSObject, PlaybackEngine {
    let events: AsyncStream<EngineEvent>
    private let continuation: AsyncStream<EngineEvent>.Continuation

    private let player = AudioPlayer()
    /// Set once in init and only used to wire the processing graph, including
    /// from SFBAudioEngine's graph-reconfiguration callback.
    nonisolated private let equalizerNode: UncheckedSendable<AVAudioUnitEQ>
    /// Decoder → song ID, read from delegate callbacks.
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
        // SFBAudioEngine starts an enqueued decoder from its current frame, so
        // positioning it first avoids starting at 0 and then seeking.
        let positioned = startAt.map { position(decoder, at: $0) } ?? true
        try player.play(decoder)
        if !positioned, let startAt {
            player.seek(time: startAt)
        }
    }

    /// Opens `decoder` and seeks it to `seconds`. Returns false if that isn't
    /// possible (the caller seeks after starting instead).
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
        player.resume()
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
