import SwiftUI
import AVKit

struct NowPlayingView: View {
    @Environment(PlaybackCoordinator.self) private var player
    @Binding var showNowPlaying: Bool
    @ScaledMetric(relativeTo: .title) private var skipIconSize: CGFloat = 32
    @ScaledMetric(relativeTo: .largeTitle) private var playIconSize: CGFloat = 64
    /// Artwork size from the space available: about a third of the height,
    /// never wider than the screen allows, at most 300 pt.
    @State private var artworkSize: CGFloat = 300

    private nonisolated static func artworkSize(for size: CGSize) -> CGFloat {
        max(160, min(300, size.height * 0.36, size.width - 48))
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.clear
                    .background(.regularMaterial)
                    .ignoresSafeArea()
                    .onGeometryChange(for: CGFloat.self) { Self.artworkSize(for: $0.size) } action: { artworkSize = $0 }

                VStack(spacing: 20) {
                    Spacer()

                    AlbumArtView(albumID: player.currentSong?.albumID ?? "", size: artworkSize)
                    .clipShape(.rect(cornerRadius: 20))
                    .shadow(radius: 20)
                    .padding(.horizontal)

                    VStack(spacing: 4) {
                        Text(player.currentSong?.name ?? "")
                            .font(.title)
                            .fontWeight(.bold)
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .frame(height: 34)

                        Text(player.currentSong.map { LibraryFormat.artist($0.artistName) } ?? "")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                            .frame(height: 24)
                    }
                    .padding(.horizontal, 40)

                    PlaybackProgressView()
                        .padding(.horizontal, 40)

                    HStack(spacing: 40) {
                        Button(action: { player.playPrevious() }) {
                            Image(systemName: "backward.fill")
                                .font(.system(size: skipIconSize))
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("accessibility.previous"))

                        Button(action: { player.togglePlayPause() }) {
                            ZStack {
                                Image(systemName: player.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: playIconSize))
                                    .foregroundStyle(.primary)
                                    .opacity(player.isLoading ? 0 : 1)

                                if player.isLoading {
                                    SongDownloadIndicator(songID: player.currentSong?.id, diameter: 40)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(player.isLoading)
                        .accessibilityLabel(playPauseLabel)

                        Button(action: { player.playNext() }) {
                            Image(systemName: "forward.fill")
                                .font(.system(size: skipIconSize))
                                .foregroundStyle(.primary)
                        }
                        .buttonStyle(.plain)
                        .disabled(!player.hasNext)
                        .opacity(player.hasNext ? 1.0 : 0.3)
                        .accessibilityLabel(Text("accessibility.next"))
                    }
                    // Grows with Dynamic Type, up to a size that still fits
                    // three buttons across.
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)

                    Spacer()
                }
                .padding(.vertical)
            }
            .navigationTitle("now_playing.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        player.stop()
                        showNowPlaying = false
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .foregroundStyle(.primary)
                    }
                    .accessibilityLabel(Text("accessibility.stop"))
                }

                ToolbarItem(placement: .topBarTrailing) {
                    AirPlayButton()
                        .frame(width: 30, height: 30)
                }
            }
        }
    }
}

private extension NowPlayingView {
    var playPauseLabel: Text {
        if player.isLoading { return Text("accessibility.loading") }
        return player.isPlaying ? Text("accessibility.pause") : Text("accessibility.play")
    }
}

/// The scrubber and time labels. The only part of Now Playing that redraws
/// continuously, and only while playing.
private struct PlaybackProgressView: View {
    @Environment(PlaybackCoordinator.self) private var player
    @State private var isScrubbing = false
    @State private var scrubTime: TimeInterval = 0

    private var duration: Double {
        let d = player.duration
        guard d.isFinite, d > 0 else { return 1.0 }
        return d
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: !player.isPlaying || isScrubbing)) { _ in
            let currentTime = safeCurrentTime
            VStack(spacing: 0) {
                ScrubberView(
                    progress: isScrubbing ? scrubTime / duration : currentTime / duration,
                    isScrubbing: $isScrubbing,
                    onScrub: { fraction in
                        let maxTime = max(duration - 5, 0)
                        scrubTime = min(fraction * duration, maxTime)
                    },
                    onScrubEnd: { fraction in
                        let maxTime = max(duration - 5, 0)
                        let seekTime = min(fraction * duration, maxTime)
                        player.seek(to: seekTime)
                    }
                )
                .accessibilityElement()
                .accessibilityLabel(Text("accessibility.playback_position"))
                .accessibilityValue(Text(verbatim: Self.spokenPosition(currentTime, of: player.currentSong?.duration ?? duration)))
                .accessibilityAdjustableAction { direction in
                    let step: TimeInterval = 15
                    switch direction {
                    case .increment:
                        player.seek(to: min(currentTime + step, max(duration - 5, 0)))
                    case .decrement:
                        player.seek(to: max(currentTime - step, 0))
                    @unknown default:
                        break
                    }
                }

                HStack {
                    Text((isScrubbing ? scrubTime : currentTime).formattedDuration)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text((player.currentSong?.duration ?? duration).formattedDuration)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// "1 minute, 5 seconds of 3 minutes, 20 seconds", localized.
    static func spokenPosition(_ time: TimeInterval, of total: TimeInterval) -> String {
        func spoken(_ seconds: TimeInterval) -> String {
            Duration.seconds(Int(max(0, seconds))).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
        }
        return String(localized: "accessibility.position_value \(spoken(time)) \(spoken(total))")
    }

    private var safeCurrentTime: Double {
        let t = player.currentTime
        guard t.isFinite else { return 0.0 }
        return max(0, min(t, duration))
    }
}

struct ScrubberView: View {
    let progress: Double
    @Binding var isScrubbing: Bool
    let onScrub: (Double) -> Void
    let onScrubEnd: (Double) -> Void

    private let trackHeight: CGFloat = 4
    private let expandedTrackHeight: CGFloat = 8
    private let hitTargetHeight: CGFloat = 44

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let clampedProgress = min(max(progress, 0), 1)
            let fillWidth = clampedProgress * width
            let currentTrackHeight = isScrubbing ? expandedTrackHeight : trackHeight

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.2))
                    .frame(height: currentTrackHeight)

                Capsule()
                    .fill(Color.primary)
                    .frame(width: max(fillWidth, currentTrackHeight), height: currentTrackHeight)
            }
            .animation(.easeOut(duration: 0.15), value: isScrubbing)
            .frame(height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        if !isScrubbing {
                            isScrubbing = true
                        }
                        let fraction = min(max(value.location.x / width, 0), 1)
                        onScrub(fraction)
                    }
                    .onEnded { value in
                        let fraction = min(max(value.location.x / width, 0), 1)
                        onScrubEnd(fraction)
                        isScrubbing = false
                    }
            )
        }
        .frame(height: hitTargetHeight)
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let routePickerView = AVRoutePickerView()
        routePickerView.tintColor = UIColor.label
        routePickerView.activeTintColor = UIColor(context.environment.appAccentColor)
        routePickerView.prioritizesVideoDevices = false
        return routePickerView
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.activeTintColor = UIColor(context.environment.appAccentColor)
    }
}
