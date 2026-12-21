import AVFoundation
import UIKit
import Foundation

enum AudioSessionEvent: Equatable, Sendable {
    case interruptionBegan
    case interruptionEnded(shouldResume: Bool)
    case routeChanged(oldDeviceUnavailable: Bool)
    case mediaServicesReset
}

@MainActor
protocol AudioSessionControlling: AnyObject {
    var events: AsyncStream<AudioSessionEvent> { get }
    var isCarAudioRoute: Bool { get }
    func configure()
    @discardableResult
    func activate() -> Bool
    func deactivate()
    func resolveInterruptionEnd(shouldResume: Bool, wantsPlayback: Bool) async -> Bool
    func canRecoverStaleInterruption() async -> Bool
}

@MainActor
final class AudioSessionController: AudioSessionControlling {
    let events: AsyncStream<AudioSessionEvent>
    private let continuation: AsyncStream<AudioSessionEvent>.Continuation
    private let session = AVAudioSession.sharedInstance()
    private var observers: [NSObjectProtocol] = []
    private(set) var isActive = false

    init() {
        (events, continuation) = AsyncStream<AudioSessionEvent>.makeStream()
        configure()
        observe()
    }

    var isCarAudioRoute: Bool {
        session.currentRoute.outputs.contains { $0.portType == .carAudio }
    }

    /// Set the category without activating; an idle active session interrupts other audio.
    func configure() {
        do {
            try session.setCategory(.playback, mode: .default)
        } catch {
            Log.session.error("Failed to configure audio session: \(error.localizedDescription, privacy: .public)")
        }
    }

    @discardableResult
    func activate() -> Bool {
        do {
            try session.setActive(true)
            isActive = true
            return true
        } catch {
            let code = (error as NSError).code
            Log.session.error("Activating audio session failed (\(code)): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    func deactivate() {
        guard isActive else { return }
        do {
            try session.setActive(false)
        } catch {
            Log.session.error("Deactivating audio session failed: \(error.localizedDescription, privacy: .public)")
        }
        isActive = false
    }

    /// iOS can report an interruption ended while other audio is still winding
    /// down (notably dictation). Wait 150 ms, then allow three 200 ms checks for
    /// the secondary-audio hint to clear before resuming.
    func resolveInterruptionEnd(shouldResume: Bool, wantsPlayback: Bool) async -> Bool {
        await waitForOtherAudioToClear(when: wantsPlayback && !shouldResume)
        let otherAudioIsPlaying = session.secondaryAudioShouldBeSilencedHint
        Log.session.info("Interruption ended: shouldResume=\(shouldResume), otherAudio=\(otherAudioIsPlaying)")
        return shouldResume || !otherAudioIsPlaying
    }

    func canRecoverStaleInterruption() async -> Bool {
        await waitForOtherAudioToClear(when: true)
        let otherAudioIsPlaying = session.secondaryAudioShouldBeSilencedHint
        Log.session.info("Stale interruption probe: otherAudio=\(otherAudioIsPlaying)")
        return !Task.isCancelled && !otherAudioIsPlaying
    }

    private func waitForOtherAudioToClear(when shouldWait: Bool) async {
        try? await Task.sleep(for: .milliseconds(150))
        guard shouldWait else { return }
        var remainingChecks = 3
        while session.secondaryAudioShouldBeSilencedHint, remainingChecks > 0, !Task.isCancelled {
            remainingChecks -= 1
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func observe() {
        let center = NotificationCenter.default
        let continuation = continuation
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { notification in
                let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let optionsRaw = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                switch typeRaw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
                case .began:
                    Log.session.info("Interruption began")
                    continuation.yield(.interruptionBegan)
                case .ended:
                    let shouldResume = AVAudioSession.InterruptionOptions(rawValue: optionsRaw).contains(.shouldResume)
                    continuation.yield(.interruptionEnded(shouldResume: shouldResume))
                default:
                    break
                }
            },
            center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { notification in
                let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let reason = reasonRaw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")
                Log.session.notice("Route changed: reason=\(reasonRaw ?? 0) outputs=\(outputs, privacy: .public)")
                continuation.yield(.routeChanged(oldDeviceUnavailable: reason == .oldDeviceUnavailable))
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { _ in
                Log.session.error("Media services were reset")
                continuation.yield(.mediaServicesReset)
            },
        ]
    }
}

enum AppLifecycleEvent: Equatable, Sendable {
    case didEnterBackground
    case didBecomeActive
}

@MainActor
final class AppLifecycleMonitor {
    let events: AsyncStream<AppLifecycleEvent>
    private var observers: [NSObjectProtocol] = []

    init() {
        let (events, continuation) = AsyncStream<AppLifecycleEvent>.makeStream()
        self.events = events
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { _ in
                continuation.yield(.didEnterBackground)
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
                continuation.yield(.didBecomeActive)
            },
        ]
    }
}
