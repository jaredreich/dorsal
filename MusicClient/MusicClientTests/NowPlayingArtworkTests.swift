import MediaPlayer
import Testing
import UIKit
@testable import MusicClient

@MainActor
struct NowPlayingArtworkTests {
    @Test func artworkCanBeRenderedOffTheMainThread() async throws {
        let image = try #require(UIImage(data: TestEnvironment.pngData()))
        let artwork = UncheckedSendable(NowPlayingController.makeArtwork(image))
        let rendered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: artwork.value.image(at: CGSize(width: 8, height: 8)) != nil)
            }
        }
        #expect(rendered)
    }

    @Test func storedArtworkIsIncludedInTheFirstUpdate() throws {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        try TestEnvironment.pngData().write(to: store.artworkURL(albumID: "a1"))
        let service = TestEnvironment.signedOutService()
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())
        let controller = NowPlayingController(artworkLoader: loader)
        var snapshot = PlaybackSnapshot()
        snapshot.currentSong = TestData.song("s1", album: "a1")

        controller.update(snapshot, elapsed: 0)
        defer { controller.update(PlaybackSnapshot(), elapsed: 0) }

        #expect(MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] != nil)
    }
}
