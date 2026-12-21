import SwiftUI

/// Plain spinner for every source; per-song download progress isn't meaningful.
struct SongDownloadIndicator: View {
    let diameter: CGFloat

    var body: some View {
        ProgressView()
            .progressViewStyle(.circular)
            .scaleEffect(diameter / 20)
    }
}
