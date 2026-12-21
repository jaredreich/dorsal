import SwiftUI

/// Shows that playback is waiting for a song's download. A plain spinner is
/// used for every source: per-song download progress isn't meaningful here,
/// and whether a server reports a known length depends on its streaming
/// implementation rather than anything the listener should notice.
struct SongDownloadIndicator: View {
    let diameter: CGFloat

    var body: some View {
        ProgressView()
            .progressViewStyle(.circular)
            .scaleEffect(diameter / 20)
    }
}
