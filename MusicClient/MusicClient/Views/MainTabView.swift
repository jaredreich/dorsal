import SwiftUI

struct MainTabView: View {
    @Environment(PlaybackCoordinator.self) private var player
    @State private var showNowPlaying = false

    var body: some View {
        GeometryReader { proxy in
            LibraryView()
                .safeAreaInset(edge: .bottom) {
                    if player.currentSong != nil {
                        // Devices with a home indicator already leave room below.
                        MiniPlayerView(showNowPlaying: $showNowPlaying,
                                       bottomPadding: proxy.safeAreaInsets.bottom == 0 ? 20 : 0)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
        }
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: player.currentSong != nil)
            .sheet(isPresented: $showNowPlaying) {
                NowPlayingView(showNowPlaying: $showNowPlaying)
                    .presentationDragIndicator(.hidden)
                    .presentationDetents([.large])
                    .interactiveDismissDisabled(false)
            }
    }
}
