import MediaPlayer
import Testing
import UIKit
@testable import MusicClient

/// MediaPlayer asks for Now Playing artwork on its own background queue. In
/// Swift 6 mode a handler that is main-actor isolated aborts the app there.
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
}
