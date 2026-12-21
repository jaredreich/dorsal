import SwiftUI

struct LibraryView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlaybackCoordinator.self) private var player
    @Environment(AppSettings.self) private var settings
    @Environment(AppSession.self) private var session
    @State private var showSettings = false
    @State private var pendingAccountAction: AccountSessionAction?

    private var selectedFilter: FilterOption {
        get { settings.selectedFilter }
        nonmutating set { settings.selectedFilter = newValue }
    }
    @State private var searchText = ""
    @State private var activeQuery = ""
    @State private var albumIDsWithMatchingSongs: Set<String> = []
    @State private var path: [Album] = []

    static let searchDebounce: Duration = .milliseconds(200)

    private var filteredAlbums: [Album] {
        let filtered = library.filteredAlbums(for: selectedFilter)

        if activeQuery.isEmpty {
            return filtered
        } else {
            return filtered.filter { album in
                fuzzyMatch(album.name, activeQuery) ||
                fuzzyMatch(album.artistName, activeQuery) ||
                albumIDsWithMatchingSongs.contains(album.id)
            }
        }
    }

    private var emptyStateIcon: String {
        if !activeQuery.isEmpty {
            return "magnifyingglass"
        }

        switch selectedFilter {
        case .library:
            return "music.note"
        case .latestAdded:
            return "calendar.badge.plus"
        case .recentlyPlayed:
            return "clock"
        case .offline:
            return "arrow.down.circle"
        }
    }

    private var emptyStateMessage: LocalizedStringKey {
        if !activeQuery.isEmpty {
            return "library.empty.no_results"
        }

        switch selectedFilter {
        case .library:
            return "library.empty.library"
        case .latestAdded:
            return "library.empty.latest_added"
        case .recentlyPlayed:
            return "library.empty.recently_played"
        case .offline:
            return "library.empty.offline"
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            let albums = filteredAlbums
            Group {
                if albums.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text(emptyStateMessage)
                        } icon: {
                            Image(systemName: emptyStateIcon)
                        }
                    }
                } else {
                    List {
                        if selectedFilter == .recentlyPlayed {
                            ForEach(albums) { album in
                                NavigationLink(value: album) {
                                    AlbumRowView(
                                        album: album,
                                        cacheState: library.albumCacheStates[album.id] ?? .notCached
                                    )
                                }
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        removeFromRecentlyPlayed(album)
                                    } label: {
                                        Label("library.remove", systemImage: "trash")
                                    }
                                }
                            }
                            .onMove { source, destination in
                                moveRecentlyPlayedAlbum(albums, from: source, to: destination)
                            }
                        } else {
                            ForEach(albums) { album in
                                NavigationLink(value: album) {
                                    AlbumRowView(
                                        album: album,
                                        cacheState: library.albumCacheStates[album.id] ?? .notCached
                                    )
                                }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .safeAreaInset(edge: .bottom) {
                        if player.currentSong != nil {
                            Color.clear.frame(height: Layout.miniPlayerBottomPadding)
                        }
                    }
                }
            }
            .navigationDestination(for: Album.self) { album in
                AlbumDetailView(album: album)
            }
            .navigationTitle(selectedFilter.localizedName)
            .navigationBarTitleDisplayMode(.inline)
            .conditionallySearchable(
                isEnabled: library.songsIndexState == .indexed,
                text: $searchText,
                prompt: Text("library.search_prompt")
            )
            .autocorrectionDisabled()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        ForEach(FilterOption.allCases, id: \.self) { option in
                            Button {
                                selectedFilter = option
                            } label: {
                                HStack {
                                    Image(systemName: option.icon)
                                    Text(option.localizedName)
                                    if selectedFilter == option {
                                        Spacer()
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: selectedFilter.icon)
                    }
                    .accessibilityLabel(Text("accessibility.filter"))
                    .accessibilityValue(Text(selectedFilter.localizedName))
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gear")
                    }
                    .accessibilityLabel(Text("settings.title"))
                }
            }
            .sheet(isPresented: $showSettings, onDismiss: completePendingAccountAction) {
                SettingsView(onAccountSessionAction: requestAccountAction)
            }
        }
        .onAppear {
            library.loadCachedAlbums()
            player.restoreSavedPlayback()
        }
        .task(id: searchText) {
            await search(searchText)
        }
        .onChange(of: library.songsIndexState == .indexed) { _, isIndexed in
            if !isIndexed { searchText = "" }
        }
    }

    private func search(_ query: String) async {
        if !query.isEmpty {
            do {
                try await Task.sleep(for: Self.searchDebounce)
            } catch {
                return
            }
        }
        let matches = await library.albumIDsMatchingSongs(query: query)
        guard !Task.isCancelled else { return }
        albumIDsWithMatchingSongs = matches
        activeQuery = query
    }

    /// Dismiss the sheet before resetting the root so the transition isn't interrupted.
    private func requestAccountAction(_ action: AccountSessionAction) {
        pendingAccountAction = action
        showSettings = false
    }

    private func completePendingAccountAction() {
        guard let action = pendingAccountAction else { return }
        pendingAccountAction = nil
        Task { await session.perform(action) }
    }

    private func removeFromRecentlyPlayed(_ album: Album) {
        library.removeFromRecentlyPlayed(albumID: album.id)
    }

    private func moveRecentlyPlayedAlbum(_ albums: [Album], from source: IndexSet, to destination: Int) {
        var albumIDs = albums.map { $0.id }
        albumIDs.move(fromOffsets: source, toOffset: destination)
        library.reorderRecentlyPlayed(albumIDs)
    }

    private func fuzzyMatch(_ string: String, _ query: String) -> Bool {
        LibraryIndex.matches(string, query)
    }
}

struct AlbumRowView: View {
    let album: Album
    let cacheState: AlbumCacheState
    @Environment(LibraryStore.self) private var library
    @Environment(\.appAccentColor) private var appAccent

    var body: some View {
        HStack(spacing: 12) {
            AlbumArtView(albumID: album.id, size: 60)

            VStack(alignment: .leading, spacing: 4) {
                Text(album.name)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)

                Text(LibraryFormat.artist(album.artistName))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }

            Spacer()

            if library.downloadingAlbumIDs.contains(album.id) {
                CircularDownloadProgress(progress: library.downloadProgress(albumID: album.id))
                    .frame(width: 20, height: 20)
            } else if library.isPinned(albumID: album.id) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(appAccent.opacity(0.6))
                    .font(.system(size: 18))
                    .frame(width: 20, height: 20)
                    .accessibilityLabel(Text("accessibility.downloaded"))
            } else if cacheState == .partial {
                Image(systemName: "circle.lefthalf.filled")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 16))
                    .frame(width: 20, height: 20)
                    .accessibilityLabel(Text("accessibility.partially_downloaded"))
            } else if cacheState == .notCached {
                Image(systemName: "icloud")
                    .foregroundStyle(.secondary)
                    .font(.system(size: 14))
                    .frame(width: 20, height: 20)
                    .accessibilityLabel(Text("accessibility.not_downloaded"))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("album.\(album.id)")
    }
}

private extension View {
    @ViewBuilder
    func conditionallySearchable(isEnabled: Bool, text: Binding<String>, prompt: Text) -> some View {
        if isEnabled {
            self.searchable(text: text, placement: .navigationBarDrawer(displayMode: .always), prompt: prompt)
        } else {
            self
        }
    }
}

