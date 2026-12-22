import SwiftUI

struct StorageSettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(LibraryStore.self) private var library
    @State private var showClearCacheAlert = false
    @State private var showClearDownloadsAlert = false
    @State private var showClearAlbumArtAlert = false
    @State private var cacheBytes = 0
    @State private var downloadsBytes = 0
    @State private var artworkBytes = 0
    @State private var recentlyPlayedCount: Int = 0

    var body: some View {
        @Bindable var settings = settings
        List {
            Section {
                Picker("settings.storage.quality", selection: $settings.audioQuality) {
                    ForEach(AudioQuality.allCases, id: \.self) { quality in
                        Text(quality.description).tag(quality)
                    }
                }

                Text("settings.storage.quality_footer")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("settings.storage.audio_quality.header")
            }

            Section("settings.storage.downloads.header") {
                HStack {
                    Text("settings.storage.downloads_size")
                    Spacer()
                    Text(LibraryFormat.bytes(downloadsBytes))
                        .foregroundStyle(.secondary)
                }

                Button(action: { showClearDownloadsAlert = true }) {
                    Text("settings.storage.clear_downloads")
                        .foregroundStyle(.red)
                }
            }

            Section {
                Toggle("settings.storage.prefetch", isOn: $settings.prefetchNextSong)

                Text("settings.storage.prefetch_footer")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Text("settings.storage.cache_size")
                    Spacer()
                    Text(LibraryFormat.bytes(cacheBytes))
                        .foregroundStyle(.secondary)
                }

                Button(action: { showClearCacheAlert = true }) {
                    Text("settings.storage.clear_cache")
                        .foregroundStyle(.red)
                }
            } header: {
                Text("settings.storage.cache.header")
            }

            Section("settings.storage.album_art.header") {
                HStack {
                    Text("settings.storage.album_art_size")
                    Spacer()
                    Text(LibraryFormat.bytes(artworkBytes))
                        .foregroundStyle(.secondary)
                }

                Button(action: { showClearAlbumArtAlert = true }) {
                    Text("settings.storage.clear_album_art")
                        .foregroundStyle(.red)
                }
            }

            Section("settings.storage.recently_played.header") {
                HStack {
                    Text("settings.storage.recently_played.albums")
                    Spacer()
                    Text(recentlyPlayedCount, format: .number)
                        .foregroundStyle(.secondary)
                }

                Button(action: {
                    library.clearRecentlyPlayed()
                    recentlyPlayedCount = 0
                }) {
                    Text("settings.storage.clear_recently_played")
                        .foregroundStyle(.red)
                }
                .disabled(recentlyPlayedCount == 0)
            }
        }
        .navigationTitle("settings.storage.title")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            updateSizes()
            recentlyPlayedCount = library.recentlyPlayedAlbumIDs.count
        }
        .alert("settings.storage.clear_downloads", isPresented: $showClearDownloadsAlert) {
            Button("common.cancel", role: .cancel) {}
            Button("common.clear", role: .destructive) {
                library.removeAllDownloads()
                updateSizes()
            }
        } message: {
            Text("settings.storage.clear_downloads.message")
        }
        .alert("settings.storage.clear_cache", isPresented: $showClearCacheAlert) {
            Button("common.cancel", role: .cancel) {}
            Button("common.clear", role: .destructive) {
                Task {
                    await library.clearCache()
                    updateSizes()
                }
            }
        } message: {
            Text("settings.storage.clear_cache.message")
        }
        .alert("settings.storage.clear_album_art", isPresented: $showClearAlbumArtAlert) {
            Button("common.cancel", role: .cancel) {}
            Button("common.clear", role: .destructive) {
                Task {
                    await library.clearArtworkCache()
                    updateSizes()
                }
            }
        } message: {
            Text("settings.storage.clear_album_art.message")
        }
    }

    private func updateSizes() {
        Task {
            let usage = await library.storageUsage()
            cacheBytes = usage.cachedAudioBytes
            downloadsBytes = usage.downloadedBytes
            artworkBytes = usage.artworkBytes
        }
    }
}
