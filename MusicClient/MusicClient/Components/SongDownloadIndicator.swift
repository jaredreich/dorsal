import SwiftUI

/// Shows how much of a song has downloaded while playback waits for it: a
/// progress ring once the download reports progress, a spinner before that.
struct SongDownloadIndicator: View {
    let songID: String?
    let diameter: CGFloat

    @Environment(Downloader.self) private var downloader

    var body: some View {
        if let songID, let progress = downloader.progress[songID], progress > 0 {
            CircularDownloadProgress(progress: progress)
                .frame(width: diameter, height: diameter)
        } else {
            ProgressView()
                .progressViewStyle(.circular)
                .scaleEffect(diameter / 20)
        }
    }
}
