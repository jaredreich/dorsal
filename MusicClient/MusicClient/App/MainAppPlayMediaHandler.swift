import Foundation
import Intents

/// Handles Siri play requests that iOS routes into the app.
final class MainAppPlayMediaHandler: NSObject, INPlayMediaIntentHandling {
    private let libraryIndex: LibraryIndex
    private let player: PlaybackCoordinator

    init(libraryIndex: LibraryIndex, player: PlaybackCoordinator) {
        self.libraryIndex = libraryIndex
        self.player = player
        super.init()
    }

    func resolveMediaItems(
        for intent: INPlayMediaIntent,
        with completion: @escaping ([INPlayMediaMediaItemResolutionResult]) -> Void
    ) {
        guard let mediaSearch = intent.mediaSearch else {
            completion([INPlayMediaMediaItemResolutionResult.unsupported()])
            return
        }

        completion(SiriMediaResolver(index: libraryIndex).resolve(mediaSearch))
    }

    func handle(intent: INPlayMediaIntent, completion: @escaping (INPlayMediaIntentResponse) -> Void) {
        // When the extension uses .continueInApp, iOS resolves mediaItems via
        // resolveMediaItems() before reaching here.
        // Play the pre-chosen item directly.
        if let mediaItems = intent.mediaItems, !mediaItems.isEmpty {
            handleResolvedMedia(mediaItems: mediaItems, completion: completion)
            return
        }

        // No resolved items, resolution must have failed
        completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
    }

    private func handleResolvedMedia(
        mediaItems: [INMediaItem],
        completion: @escaping (INPlayMediaIntentResponse) -> Void
    ) {
        guard let identifier = mediaItems[0].identifier else {
            completion(INPlayMediaIntentResponse(code: .success, userActivity: nil))
            return
        }
        let type = mediaItems[0].type
        // Intents completion handlers may be called from any thread.
        let completion = UncheckedSendable(completion)
        let libraryIndex = libraryIndex
        let player = player
        Task { @MainActor in
            Self.play(identifier: identifier, type: type, libraryIndex: libraryIndex, player: player)
            completion.value(INPlayMediaIntentResponse(code: .success, userActivity: nil))
        }
    }

    @MainActor
    private static func play(
        identifier: String,
        type: INMediaItemType,
        libraryIndex: LibraryIndex,
        player: PlaybackCoordinator
    ) {
        if type == .album {
            let songs = libraryIndex.songs(inAlbum: identifier)
            guard !songs.isEmpty else { return }
            player.play(queue: songs.sortedByTrack(), startIndex: 0)
        } else if type == .song {
            let allAlbums = libraryIndex.albums
            let allSongs = libraryIndex.songs(inAlbums: allAlbums)
            if let song = allSongs.first(where: { $0.id == identifier }) {
                let sortedSongs = libraryIndex.songs(inAlbum: song.albumID).sortedByTrack()
                if let songIndex = sortedSongs.firstIndex(where: { $0.id == identifier }) {
                    player.play(queue: sortedSongs, startIndex: songIndex)
                }
            }
        }
    }
}
