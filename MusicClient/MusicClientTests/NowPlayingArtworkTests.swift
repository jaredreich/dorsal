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
}
