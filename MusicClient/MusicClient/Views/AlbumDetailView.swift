import SwiftUI

struct AlbumDetailView: View {
    @Environment(PlaybackCoordinator.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(MediaStore.self) private var mediaStore
    @Environment(NetworkMonitor.self) private var network
    @Environment(\.appAccentColor) private var appAccent
    let album: Album

    @State private var songs: [Song] = []
    @State private var showDownloadAlert = false
    @State private var showClearCacheAlert = false
    @State private var cachedBytes = 0

    private var isOffline: Bool { network.isOffline }

    private var isDownloading: Bool {
        library.downloadingAlbumIDs.contains(album.id)
    }

    private var hasCachedSongs: Bool {
        songs.contains { song in
            library.isCached(songID: song.id)
        }
    }

    /// The album's cached files; measuring them happens off the main thread
    /// whenever this changes.
    private var cachedFileURLs: [URL] {
        songs.compactMap { mediaStore.cachedFileURL(for: $0.id) }
    }


    private var hasMultipleDiscs: Bool {
        album.hasMultipleDiscs(songs: songs)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 12) {
                    AlbumArtView(albumID: album.id, size: 250)
                    .shadow(radius: 10)

                    VStack(spacing: 0) {
                        Text(album.name)
                            .font(.title)
                            .fontWeight(.bold)
                            .multilineTextAlignment(.center)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)

                        Text(LibraryFormat.artist(album.artistName))
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.5)
                    }
                }
                .padding()

                Button(action: playAlbum) {
                    Label("album.play", systemImage: "play.fill")
                        .font(.headline)
                        .foregroundStyle(appAccent)
                        .frame(maxWidth: 300)
                        .padding(.vertical, 12)
                        .background(.ultraThinMaterial)
                        .background(appAccent.opacity(0.3))
                        .clipShape(.rect(cornerRadius: 12))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(.white.opacity(0.2), lineWidth: 1)
                        }
                }
                .disabled(songs.isEmpty || (isOffline && !songs.contains { isSongPlayable($0) }))
                .padding(.vertical, -8)

                if songs.isEmpty {
                    ContentUnavailableView(
                        "album.empty.title",
                        systemImage: "music.note.list",
                        description: Text("album.empty.subtitle")
                    )
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                            VStack(spacing: 0) {
                                if hasMultipleDiscs && (index == 0 || songs[index - 1].discNumber != song.discNumber) {
                                    Text(LibraryFormat.disc(song.discNumber ?? 1))
                                        .font(.headline)
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal)
                                        .padding(.vertical, 12)
                                        .background(Color(.systemGroupedBackground))
                                }

                                Button(action: { playSong(at: index) }) {
                                    SongRowView(
                                        song: song,
                                        isCurrentlyPlaying: player.currentSong?.id == song.id,
                                        isCached: library.isCached(songID: song.id),
                                        isDownloading: library.isDownloading(songID: song.id)
                                    )
                                    .opacity(isSongPlayable(song) ? 1.0 : 0.4)
                                }
                                .buttonStyle(.plain)
                                .disabled(!isSongPlayable(song))
                                .contextMenu {
                                    SongInfoContextMenu(song: song)
                                }

                                if index < songs.count - 1 {
                                    let nextSong = songs[index + 1]
                                    let isNextSongNewDisc = hasMultipleDiscs && nextSong.discNumber != song.discNumber

                                    if !isNextSongNewDisc {
                                        Divider()
                                            .padding(.leading, 60)
                                    }
                                }
                            }
                        }
                    }
                    .background(Color(.systemBackground))

                    VStack(alignment: .center, spacing: 4) {
                        if let year = album.year {
                            Text(String(year))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }

                        Text(LibraryFormat.albumSummary(year: nil, songs: songs))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)

                        if cachedBytes > 0 {
                            Text("album.cached_size \(LibraryFormat.bytes(cachedBytes))")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal)
                    .padding(.top, 8)
                    .padding(.bottom)
                }

                if player.currentSong != nil {
                    Spacer(minLength: Layout.miniPlayerBottomPadding)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !library.isPinned(albumID: album.id) && hasCachedSongs && !isDownloading {
                    Menu {
                        Button {
                            showDownloadAlert = true
                        } label: {
                            Label("album.download", systemImage: "arrow.down.circle")
                        }

                        Button {
                            showClearCacheAlert = true
                        } label: {
                            Label("album.clear_cache", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "arrow.down.circle")
                    }
                    .accessibilityLabel(Text("accessibility.download_options"))
                    .disabled(songs.isEmpty)
                } else if isDownloading {
                    Button {
                        library.cancelAlbumDownload(albumID: album.id)
                    } label: {
                        CircularDownloadProgress(progress: library.downloadProgress(albumID: album.id))
                            .frame(width: 20, height: 20)
                    }
                    .accessibilityLabel(Text("accessibility.cancel_download"))
                } else {
                    Button {
                        showDownloadAlert = true
                    } label: {
                        if library.isPinned(albumID: album.id) {
                            Image(systemName: "arrow.down.circle.fill")
                                .foregroundStyle(appAccent)
                        } else {
                            Image(systemName: "arrow.down.circle")
                        }
                    }
                    .accessibilityLabel(library.isPinned(albumID: album.id) ? Text("accessibility.remove_download") : Text("album.download"))
                    .disabled(songs.isEmpty)
                }
            }
        }
        .onAppear {
            loadSongs()
        }
        .task(id: cachedFileURLs) {
            cachedBytes = await MediaStore.totalSize(of: cachedFileURLs)
        }
        .onChange(of: isOffline) {
            updatePlaybackQueueForConnectivity()
        }
        .alert(library.isPinned(albumID: album.id) ? LocalizedStringKey("album.undownload_alert.title") : LocalizedStringKey("album.download_alert.title"), isPresented: $showDownloadAlert) {
            Button("common.cancel", role: .cancel) {}
            if library.isPinned(albumID: album.id) {
                Button("common.clear", role: .destructive) {
                    deleteAlbum()
                }
            } else {
                Button("album.download") {
                    downloadAlbum()
                }
            }
        } message: {
            if library.isPinned(albumID: album.id) {
                Text("album.undownload_alert.message")
            } else {
                Text("album.download_alert.message")
            }
        }
        .alert("album.clear_cache_alert.title", isPresented: $showClearCacheAlert) {
            Button("common.cancel", role: .cancel) {}
            Button("common.clear", role: .destructive) {
                clearCache()
            }
        } message: {
            Text("album.clear_cache_alert.message")
        }
    }

    private func loadSongs() {
        let metadataSongs = library.songs(forAlbumID: album.id).sortedByTrack()
        if !metadataSongs.isEmpty {
            songs = metadataSongs
        }
    }

    private func isSongPlayable(_ song: Song) -> Bool {
        !isOffline || library.isCached(songID: song.id)
    }

    private func playAlbum() {
        guard !songs.isEmpty else { return }
        if isOffline {
            let playableSongs = songs.filter { isSongPlayable($0) }
            guard !playableSongs.isEmpty else { return }
            player.play(queue: playableSongs, startIndex: 0)
        } else {
            player.play(queue: songs, startIndex: 0)
        }
    }

    private func playSong(at index: Int) {
        if songs[index].id == player.currentSong?.id {
            if !player.isPlaying { player.resume() }
            return
        }
        if isOffline {
            let playableSongs = songs.filter { isSongPlayable($0) }
            guard let playableIndex = playableSongs.firstIndex(where: { $0.id == songs[index].id }) else { return }
            player.play(queue: playableSongs, startIndex: playableIndex)
        } else {
            player.play(queue: songs, startIndex: index)
        }
    }

    private func updatePlaybackQueueForConnectivity() {
        guard let currentSong = player.currentSong,
              currentSong.albumID == album.id else { return }

        if isOffline {
            let playableSongs = songs.filter { isSongPlayable($0) }
            player.updateQueue(playableSongs)
        } else {
            player.updateQueue(songs)
        }
    }

    private func downloadAlbum() {
        library.downloadAlbum(album, songs: songs)
    }

    private func deleteAlbum() {
        library.removeDownload(albumID: album.id)
    }

    private func clearCache() {
        for song in songs {
            library.deleteCachedSong(songID: song.id)
        }
    }
}

struct SongRowView: View {
    let song: Song
    let isCurrentlyPlaying: Bool
    let isCached: Bool
    let isDownloading: Bool
    @Environment(\.appAccentColor) private var appAccent

    var body: some View {
        HStack(spacing: 12) {
            Text(song.trackNumber ?? 0, format: .number)
                .font(.subheadline)
                .foregroundStyle(isCurrentlyPlaying ? appAccent : .secondary)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 4) {
                Text(song.name)
                    .font(.body)
                    .foregroundStyle(isCurrentlyPlaying ? appAccent : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }

            Spacer()

            if isDownloading {
                ProgressView()
                    .progressViewStyle(.circular)
                    .scaleEffect(0.7)
                    .frame(width: 16, height: 16)
                    .accessibilityLabel(Text("accessibility.downloading"))
            } else if isCached {
                Image(systemName: "circle.fill")
                    .foregroundStyle(.gray)
                    .font(.system(size: 6))
                    .accessibilityLabel(Text("accessibility.downloaded"))
            }

            if let duration = song.duration {
                Text(duration.formattedDuration)
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .padding()
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrentlyPlaying ? .isSelected : [])
        .accessibilityIdentifier("song.\(song.id)")
    }
}

struct SongInfoContextMenu: View {
    let song: Song
    @Environment(MediaStore.self) private var mediaStore

    private var fileInfo: (format: String, size: String, bitrate: String)? {
        guard let url = mediaStore.cachedFileURL(for: song.id),
              let fileSize = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            return nil
        }
        let bitrate = song.duration.flatMap { LibraryFormat.bitrate(bytes: fileSize, duration: $0) }
        return (url.pathExtension.uppercased(), LibraryFormat.bytes(fileSize), bitrate ?? String(localized: "general.unknown"))
    }

    var body: some View {
        Text(verbatim: song.name)
        Text(verbatim: song.albumName)
        Text(verbatim: LibraryFormat.artist(song.artistName))
        if let disc = song.discNumber {
            Text("song_info.disc \(disc)")
        }
        if let track = song.trackNumber {
            Text("song_info.track \(track)")
        }
        if let duration = song.duration {
            Text("song_info.duration \(duration.formattedDuration)")
        }
        if let info = fileInfo {
            Text("song_info.cached")
            Text("song_info.format \(info.format)")
            Text("song_info.bitrate \(info.bitrate)")
            Text("song_info.size \(info.size)")
        } else {
            Text("song_info.not_cached")
        }
    }
}