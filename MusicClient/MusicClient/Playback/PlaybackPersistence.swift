import Foundation

@MainActor
protocol PlaybackPersisting: AnyObject {
    func load() -> SavedPlaybackState?
    func save(_ state: SavedPlaybackState)
    func clear()
}

@MainActor
final class PlaybackPersistence: PlaybackPersisting {
    private let settings: AppSettings

    init(settings: AppSettings) {
        self.settings = settings
    }

    func load() -> SavedPlaybackState? {
        settings.savedPlayback
    }

    func save(_ state: SavedPlaybackState) {
        guard state != settings.savedPlayback else { return }
        settings.savedPlayback = state
    }

    func clear() {
        settings.savedPlayback = nil
    }
}
