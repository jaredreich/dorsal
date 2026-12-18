import Foundation
import MediaPlayer

enum RemoteCommand: Equatable, Sendable {
    case play
    case pause
    case togglePlayPause
    case next
    case previous
    case seek(TimeInterval)
}

@MainActor
protocol RemoteCommandHandling: AnyObject {
    /// `handler` returns false when there's nothing to act on.
    func register(handler: @escaping @MainActor (RemoteCommand) -> Bool)
    func updateAvailability(_ snapshot: PlaybackSnapshot)
}

/// Lock Screen, Control Center, headphone and CarPlay transport controls.
/// Forwards commands to the coordinator; never touches the engine or session.
@MainActor
final class RemoteCommandController: RemoteCommandHandling {
    private let center = MPRemoteCommandCenter.shared()
    private var isRegistered = false

    func register(handler: @escaping @MainActor (RemoteCommand) -> Bool) {
        guard !isRegistered else { return }
        isRegistered = true

        // MPRemoteCommandCenter calls handlers on the main thread.
        func add(_ command: MPRemoteCommand, _ makeCommand: @escaping @MainActor (MPRemoteCommandEvent) -> RemoteCommand?) {
            command.addTarget { event in
                MainActor.assumeIsolated {
                    guard let remoteCommand = makeCommand(event) else { return .commandFailed }
                    return handler(remoteCommand) ? .success : .noActionableNowPlayingItem
                }
            }
        }
        add(center.playCommand) { _ in .play }
        add(center.pauseCommand) { _ in .pause }
        add(center.togglePlayPauseCommand) { _ in .togglePlayPause }
        add(center.nextTrackCommand) { _ in .next }
        add(center.previousTrackCommand) { _ in .previous }
        add(center.changePlaybackPositionCommand) { event in
            (event as? MPChangePlaybackPositionCommandEvent).map { .seek($0.positionTime) }
        }
    }

    func updateAvailability(_ snapshot: PlaybackSnapshot) {
        let hasSong = snapshot.currentSong != nil
        center.playCommand.isEnabled = hasSong
        center.pauseCommand.isEnabled = hasSong
        center.togglePlayPauseCommand.isEnabled = hasSong
        center.nextTrackCommand.isEnabled = hasSong && snapshot.hasNext
        center.previousTrackCommand.isEnabled = hasSong
        // Scrubbing works while paused; it's applied when playback resumes.
        center.changePlaybackPositionCommand.isEnabled = hasSong && !snapshot.isLoading
    }
}
