import SwiftUI

struct SettingsView: View {
    private enum SyncKind {
        case quick
        case full
    }

    @EnvironmentObject var jellyfinService: JellyfinService
    @EnvironmentObject var albumStateManager: AlbumStateManager
    @EnvironmentObject var searchManager: SearchManager
    @State private var showLogoutAlert = false
    @State private var showQuickSyncAlert = false
    @State private var showFullSyncAlert = false
    @State private var activeSync: SyncKind?
    @State private var displayedSyncProgress: Double = 0
    @State private var albumCount = 0
    @State private var songCount = 0
    @State private var totalHours = 0.0

    private var isSyncBusy: Bool {
        albumStateManager.isSyncing || activeSync != nil
    }

    private var isIndexing: Bool {
        if case .indexing = albumStateManager.songsIndexState {
            return true
        }
        return false
    }

    var body: some View {
        NavigationView {
            List {
                Section {
                    HStack {
                        Text("settings.sync.last_synced")
                            .foregroundColor(.secondary)
                        Spacer()
                        if let lastSync = albumStateManager.lastSyncDate {
                            Text(lastSync.formatted(date: .abbreviated, time: .shortened))
                                .foregroundColor(.secondary)
                                .font(.caption)
                        }
                    }

                    Button(action: { showQuickSyncAlert = true }) {
                        HStack {
                            Text("settings.sync.quick_sync")
                            Spacer()
                            if activeSync == .quick {
                                CircularDownloadProgress(progress: displayedSyncProgress)
                                    .frame(width: 20, height: 20)
                            }
                        }
                    }
                    .foregroundColor(.appAccent)
                    .disabled(isSyncBusy || albumStateManager.songsIndexState != .indexed)

                    Button(action: { showFullSyncAlert = true }) {
                        HStack {
                            Text("settings.sync.full_sync")
                            Spacer()
                            if activeSync == .full {
                                CircularDownloadProgress(progress: displayedSyncProgress)
                                    .frame(width: 20, height: 20)
                            }
                        }
                    }
                    .foregroundColor(.red)
                    .disabled(isSyncBusy || isIndexing)

                    HStack {
                        Text("settings.sync.indexed")
                            .foregroundColor(.secondary)
                        Spacer()
                        switch albumStateManager.songsIndexState {
                        case .notIndexed:
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.red)
                                .font(.system(size: 16))
                        case .indexing(let progress):
                            CircularDownloadProgress(progress: progress)
                                .frame(width: 20, height: 20)
                        case .indexed:
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                                .font(.system(size: 16))
                        }
                    }
                } header: {
                    Text("settings.sync.header")
                }

                Section("settings.general.header") {
                    NavigationLink(destination: AppearanceSettingsView()) {
                        Text("settings.appearance.title")
                    }
                    NavigationLink(destination: EqualizerSettingsView()) {
                        Text("settings.equalizer.title")
                    }
                    NavigationLink(destination: StorageSettingsView()) {
                        Text("settings.storage.title")
                    }
                }

                Section("settings.library.header") {
                    HStack {
                        Text("settings.library.albums")
                        Spacer()
                        Text(verbatim: "\(albumCount)")
                            .foregroundColor(.secondary)
                    }

                    HStack {
                        Text("settings.library.songs")
                        Spacer()
                        Text(verbatim: "\(songCount)")
                            .foregroundColor(.secondary)
                    }

                    HStack {
                        Text("settings.library.total_duration")
                        Spacer()
                        Text(String(format: "%.1f hours", totalHours))
                            .foregroundColor(.secondary)
                    }
                }

                Section("settings.account.header") {
                    if let serverUrl = jellyfinService.authState.serverUrl {
                        HStack {
                            Text("settings.account.server")
                            Spacer()
                            Text(serverUrl)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                                .truncationMode(.middle)
                        }
                    }

                    if let username = jellyfinService.authState.username {
                        HStack {
                            Text("settings.account.user")
                            Spacer()
                            Text(username)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                        }
                    }

                    Button(action: { showLogoutAlert = true }) {
                        Text("settings.account.sign_out")
                            .foregroundColor(.red)
                    }
                }

                Section("settings.about.header") {
                    HStack {
                        Text("settings.about.version")
                        Spacer()
                        Text(Versioning.version)
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("settings.about.build")
                        Spacer()
                        Text(Versioning.build)
                            .foregroundColor(.secondary)
                    }
                    NavigationLink(destination: CreditsView()) {
                        Text("settings.about.credits")
                    }
                }
            }
            .navigationTitle("settings.title")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                loadLibraryStats()
            }
            .alert("settings.account.sign_out", isPresented: $showLogoutAlert) {
                Button("common.cancel", role: .cancel) {}
                Button("settings.account.sign_out", role: .destructive) {
                    jellyfinService.logout()
                }
            } message: {
                Text("settings.account.sign_out_alert.message")
            }
            .alert("settings.sync.quick_sync", isPresented: $showQuickSyncAlert) {
                Button("common.cancel", role: .cancel) {}
                Button("settings.sync.quick_sync") {
                    quickSync()
                }
            } message: {
                Text("settings.sync.quick_sync_alert.message")
            }
            .alert("settings.sync.full_sync", isPresented: $showFullSyncAlert) {
                Button("common.cancel", role: .cancel) {}
                Button("settings.sync.full_sync", role: .destructive) {
                    fullSync()
                }
            } message: {
                Text("settings.sync.full_sync_alert.message")
            }
        }
    }

    private func quickSync() {
        runSync(.quick) {
            try? await albumStateManager.quickSync()
            loadLibraryStats()
        }
    }

    private func fullSync() {
        runSync(.full) {
            try? await albumStateManager.sync()
            loadLibraryStats()
        }
    }

    @MainActor
    private func runSync(_ kind: SyncKind, operation: @escaping () async -> Void) {
        activeSync = kind
        displayedSyncProgress = 0

        Task {
            let start = Date()
            let progressTask = Task {
                await updateSyncProgress(since: start)
            }

            await operation()

            // Keep the spinner visible long enough to read even when sync finishes instantly.
            let remaining = max(0, 1.0 - Date().timeIntervalSince(start))
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }

            progressTask.cancel()
            withAnimation(.linear(duration: 0.2)) {
                displayedSyncProgress = 1
            }
            try? await Task.sleep(nanoseconds: 300_000_000)

            activeSync = nil
            displayedSyncProgress = 0
        }
    }

    @MainActor
    private func updateSyncProgress(since start: Date) async {
        while !Task.isCancelled {
            let elapsed = Date().timeIntervalSince(start)
            // Ease toward completion without reaching it until the sync actually finishes.
            let fakeProgress = min(0.95, elapsed / (elapsed + 1.0))
            let actualProgress = min(albumStateManager.albumSyncProgress, 0.95)
            displayedSyncProgress = max(fakeProgress, actualProgress)
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func loadLibraryStats() {
        let albums = searchManager.getAllAlbumsFromMetadata()
        let songEntries = searchManager.getAllSongsIndex()
        albumCount = albums.count
        songCount = songEntries.count
        totalHours = songEntries.compactMap(\.duration).reduce(0, +) / 3600.0
    }
}
