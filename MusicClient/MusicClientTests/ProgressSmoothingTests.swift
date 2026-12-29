import Foundation
import Testing
@testable import MusicClient

@MainActor
struct ProgressSmoothingTests {
    @Test func combinesEasedAndActualProgressBelowCompletion() {
        #expect(ProgressSmoothing.displayedProgress(elapsed: 0, actual: 0) == 0)
        #expect(ProgressSmoothing.displayedProgress(elapsed: 1, actual: 0) == 0.5)
        #expect(ProgressSmoothing.displayedProgress(elapsed: 100, actual: 0) == 0.95)
        #expect(ProgressSmoothing.displayedProgress(elapsed: 0, actual: 0.6) == 0.6)
        #expect(ProgressSmoothing.displayedProgress(elapsed: 100, actual: 1) == 0.95)
    }
}
