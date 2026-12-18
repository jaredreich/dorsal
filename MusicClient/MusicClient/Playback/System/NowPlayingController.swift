import Foundation
import MediaPlayer
import UIKit

@MainActor
protocol NowPlayingPublishing: AnyObject {
    /// Publishes `snapshot` with the live `elapsed` position; nil song clears it.
    func update(_ snapshot: PlaybackSnapshot, elapsed: TimeInterval)
}

/// Publishes the system Now Playing info (Lock Screen, Control Center,
/// CarPlay) from the playback snapshot.
@MainActor
final class NowPlayingController: NowPlayingPublishing {
    private let artworkLoader: ArtworkLoader
    private let infoCenter = MPNowPlayingInfoCenter.default()
    private var artwork: (albumID: String, value: MPMediaItemArtwork)?
    private var loadingArtworkForAlbumID: String?
    private var lastSnapshot: PlaybackSnapshot?
    private var lastElapsed: TimeInterval = 0

    init(artworkLoader: ArtworkLoader) {
        self.artworkLoader = artworkLoader
    }

    func update(_ snapshot: PlaybackSnapshot, elapsed: TimeInterval) {
        lastSnapshot = snapshot
        lastElapsed = elapsed

        guard let song = snapshot.currentSong else {
            infoCenter.playbackState = .stopped
            infoCenter.nowPlayingInfo = nil
            artwork = nil
            return
        }

        let duration = snapshot.duration.isFinite && snapshot.duration > 0 ? snapshot.duration : 0
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.name,
            MPMediaItemPropertyArtist: LibraryFormat.artist(song.artistName),
            MPMediaItemPropertyAlbumTitle: song.albumName,
            MPMediaItemPropertyAlbumArtist: LibraryFormat.artist(song.artistName),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: false,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed.isFinite ? max(0, elapsed) : 0,
            MPNowPlayingInfoPropertyPlaybackRate: snapshot.isPlaying ? 1.0 : 0.0,
            // The resume rate, not the current rate. Leaving it at 1.0 keeps a
            // paused item playable from system media controls.
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if artwork?.albumID != song.albumID, let image = artworkLoader.cachedOrStoredImage(for: song.albumID) {
            // Stored artwork is shown with the song's first update, so the
            // Lock Screen and CarPlay never flash an empty artwork slot.
            artwork = (song.albumID, Self.makeArtwork(image))
        }
        if let artwork, artwork.albumID == song.albumID {
            info[MPMediaItemPropertyArtwork] = artwork.value
        } else {
            loadArtwork(albumID: song.albumID)
        }

        infoCenter.nowPlayingInfo = info
        infoCenter.playbackState = snapshot.isPlaying ? .playing : .paused
    }

    private func loadArtwork(albumID: String) {
        guard loadingArtworkForAlbumID != albumID else { return }
        loadingArtworkForAlbumID = albumID
        Task {
            let image = await artworkLoader.image(for: albumID)
            guard loadingArtworkForAlbumID == albumID else { return }
            loadingArtworkForAlbumID = nil
            // Drop it if the song changed while loading.
            guard let image, let snapshot = lastSnapshot, snapshot.currentSong?.albumID == albumID else { return }
            artwork = (albumID, Self.makeArtwork(image))
            update(snapshot, elapsed: lastElapsed)
        }
    }

    /// MediaPlayer calls the request handler on its own background queue, so
    /// the handler must not be main-actor isolated: in Swift 6 a closure
    /// written in this (main-actor) class would be, and the runtime's
    /// isolation check would abort the app. Building it in a nonisolated
    /// function keeps it isolation-free.
    nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
