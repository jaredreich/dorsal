import SwiftUI

/// The floating player above the library: tap it to open Now Playing; play,
/// pause and next work in place.
struct MiniPlayerView: View {
    @Environment(PlaybackCoordinator.self) private var player
    @Binding var showNowPlaying: Bool
    /// Space below the capsule (devices without a home indicator).
    var bottomPadding: CGFloat = 0

    @State private var touchLocation: CGPoint = .zero
    @State private var size: CGSize = .zero

    /// Width kept free for the controls overlaid on the trailing edge.
    private static let controlsWidth: CGFloat = 88

    var body: some View {
        Button {
            showNowPlaying = true
        } label: {
            HStack(spacing: 12) {
                AlbumArtView(albumID: player.currentSong?.albumID ?? "", size: 40)
                    .clipShape(.rect(cornerRadius: 8))
                    .padding(.leading, 4)

                VStack(alignment: .leading, spacing: 2) {
                    Text(player.currentSong?.name ?? "")
                        .font(.callout)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)

                    Text(player.currentSong.map { LibraryFormat.artist($0.artistName) } ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Color.clear
                    .frame(width: Self.controlsWidth)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .frame(height: 60)
            .contentShape(Capsule())
        }
        .buttonStyle(MiniPlayerCapsuleStyle(touchLocation: unitTouchLocation))
        // The glow follows the finger; the button handles the tap.
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { touchLocation = $0.location })
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
        .accessibilityHint(Text("accessibility.show_now_playing"))
        .accessibilityIdentifier("miniPlayer.song")
        .overlay(alignment: .trailing) {
            controls
                .padding(.trailing, 12)
        }
        // The capsule has a fixed height; text grows up to what fits.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, 20)
        .padding(.top, 10)
        .padding(.bottom, bottomPadding)
    }

    private var unitTouchLocation: UnitPoint {
        guard size.width > 0, size.height > 0 else { return .center }
        return UnitPoint(x: touchLocation.x / size.width, y: touchLocation.y / size.height)
    }

    private var controls: some View {
        HStack(spacing: 0) {
            Button {
                player.togglePlayPause()
            } label: {
                ZStack {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .foregroundStyle(.primary)
                        .opacity(player.isLoading ? 0 : 1)

                    if player.isLoading {
                        SongDownloadIndicator(songID: player.currentSong?.id, diameter: 20)
                    }
                }
                .frame(width: 44, height: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(player.isLoading)
            .accessibilityLabel(player.isLoading ? Text("accessibility.loading")
                                : player.isPlaying ? Text("accessibility.pause") : Text("accessibility.play"))
            .accessibilityIdentifier("miniPlayer.playPause")

            Button {
                player.playNext()
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title3)
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .disabled(!player.hasNext)
            .opacity(player.hasNext ? 1.0 : 0.3)
            .accessibilityLabel(Text("accessibility.next"))
            .accessibilityIdentifier("miniPlayer.next")
        }
    }
}

/// The glass capsule, with a highlight under the finger while pressed.
private struct MiniPlayerCapsuleStyle: ButtonStyle {
    var touchLocation: UnitPoint

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                ZStack {
                    Capsule()
                        .fill(.ultraThinMaterial)

                    if configuration.isPressed {
                        Capsule()
                            .fill(
                                RadialGradient(
                                    colors: [.white.opacity(0.15), .white.opacity(0.05), .clear],
                                    center: touchLocation,
                                    startRadius: 0,
                                    endRadius: 100
                                )
                            )
                            .blendMode(.overlay)
                    }

                    Capsule()
                        .strokeBorder(
                            LinearGradient(colors: [.white.opacity(0.3), .white.opacity(0.1)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 0.5
                        )
                }
            }
            .shadow(color: .black.opacity(0.1), radius: 10, x: 0, y: 5)
    }
}
