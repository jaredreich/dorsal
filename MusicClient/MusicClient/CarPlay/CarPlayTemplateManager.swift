import CarPlay
import Foundation
import MediaPlayer
import Combine

@MainActor
class CarPlayTemplateManager: NSObject {
    private enum CarPlayDataChange {
        case recentlyPlayed
        case downloads
        case library
        case offline
        case albumMetadata(String)
    }

    private struct PlaybackIndicatorState: Equatable {
        let isPlaying: Bool
        let songId: String?
        let albumId: String?
    }

    private var interfaceController: CPInterfaceController?
    private let jellyfinService: JellyfinService
    private let albumStateManager: AlbumStateManager
    private let audioPlayer: AudioPlayerManager
    private let imageCache: any ImageCaching
    private let downloadManager: any DownloadManaging
    private let searchManager: any SearchManaging

    private var authStateObserver: AnyCancellable?
    private var dataObserver: AnyCancellable?
    private var shouldNavigateToNowPlayingOnStart = false
    private var navigationOriginTemplate: CPTemplate?
    private var hasReceivedInitialTabSelection = false
    private var songItems: [String: CPListItem] = [:]
    private var albumItemsByFilter: [FilterOption: [String: [CPListItem]]] = [:]
    private var playbackObserver: AnyCancellable?
    private var tabBarTemplate: CPTabBarTemplate?
    private var libraryTemplates: [FilterOption: CPListTemplate] = [:]
    private var albumDetailTemplate: CPListTemplate?
    private var albumDetailAlbum: Album?
    private var albumDetailNeedsRefresh = false
    private var pendingSelectionCompletion: (() -> Void)?
    private var pendingSelectionSongId: String?
    private var lastPlaybackIndicatorState: PlaybackIndicatorState?
    private var playbackIndicatorRefreshPending = false

    init(jellyfinService: JellyfinService? = nil,
         albumStateManager: AlbumStateManager? = nil,
         audioPlayer: AudioPlayerManager? = nil,
         imageCache: (any ImageCaching)? = nil,
         downloadManager: (any DownloadManaging)? = nil,
         searchManager: (any SearchManaging)? = nil) {
        self.jellyfinService = jellyfinService ?? JellyfinService.shared
        self.albumStateManager = albumStateManager ?? AlbumStateManager.shared
        self.audioPlayer = audioPlayer ?? AudioPlayerManager.shared
        self.imageCache = imageCache ?? ImageCacheManager.shared
        self.downloadManager = downloadManager ?? DownloadManager.shared
        self.searchManager = searchManager ?? SearchManager.shared
        super.init()
    }

    func connect(_ interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        self.interfaceController?.delegate = self

        // Show Now Playing on connect unless the user navigates first.
        shouldNavigateToNowPlayingOnStart = true
        navigationOriginTemplate = nil

        // Build from current state before subscribing so initial replays don't reset the root.
        setupRootTemplate()
        addObservers()
        observeAuthStateChanges()

        audioPlayer.activateAudioSession()

        // Connecting must not autoplay. Prepare paused unless audio is already
        // playing on the phone.
        if !audioPlayer.isPlaying {
            audioPlayer.preparePausedPlayback()
        }
    }

    func disconnect() {
        audioPlayer.persistPlaybackState()
        authStateObserver = nil
        dataObserver = nil
        playbackObserver = nil
        cancelPendingSelection()
        songItems.removeAll()
        albumItemsByFilter.removeAll()
        libraryTemplates.removeAll()
        albumDetailTemplate = nil
        albumDetailAlbum = nil
        albumDetailNeedsRefresh = false
        lastPlaybackIndicatorState = nil
        playbackIndicatorRefreshPending = false
        tabBarTemplate = nil
        interfaceController = nil
    }

    private func observeAuthStateChanges() {
        authStateObserver = jellyfinService.$authState
            .dropFirst()
            .sink { [weak self] authState in
                Task { @MainActor in
                    // When auth state changes, refresh the root template
                    // (user logs in on the phone, so carplay should refresh)
                    self?.setupRootTemplate()
                }
            }
    }

    private func createPlaceholderImage(icon: String = "music.note") -> UIImage {
        let size = CGSize(width: 60, height: 60)
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            let colors = [UIColor.systemGray.cgColor, UIColor.systemGray2.cgColor]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])!
            context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])

            let iconSize: CGFloat = 30
            let iconOrigin = CGPoint(x: (size.width - iconSize) / 2, y: (size.height - iconSize) / 2)
            let iconRect = CGRect(origin: iconOrigin, size: CGSize(width: iconSize, height: iconSize))

            if let iconImage = UIImage(systemName: icon)?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                iconImage.draw(in: iconRect)
            }
        }
    }

    private func setupRootTemplate() {
        // Check if user is authenticated
        guard jellyfinService.authState.serverUrl != nil,
              jellyfinService.authState.userId != nil,
              jellyfinService.authState.accessToken != nil else {
            // Show message to connect to Jellyfin server
            createUnauthenticatedTemplate()
            return
        }

        // Only load cached albums without fetching from server
        albumStateManager.loadCachedAlbums()
        createRootTemplate()
    }

    private func createUnauthenticatedTemplate() {
        albumItemsByFilter.removeAll()
        libraryTemplates.removeAll()
        albumDetailTemplate = nil
        albumDetailAlbum = nil
        albumDetailNeedsRefresh = false
        tabBarTemplate = nil
        hasReceivedInitialTabSelection = false
        lastPlaybackIndicatorState = currentPlaybackIndicatorState
        playbackIndicatorRefreshPending = false

        let item = CPListItem(
            text: String(localized: "carplay.unauthenticated.title"),
            detailText: String(localized: "carplay.unauthenticated.message")
        )
        // .none makes it non-clickable
        item.accessoryType = .none

        let section = CPListSection(items: [item])
        let template = CPListTemplate(title: String(localized: "general.app_name"), sections: [section])

        interfaceController?.setRootTemplate(template, animated: true, completion: nil)
    }

    private func createRootTemplate() {
        // CPNowPlayingTemplate should NOT be in a tab bar
        // it's managed automatically by carplay when audio is playing,
        // just register as an observer
        CPNowPlayingTemplate.shared.add(self)

        CPNowPlayingTemplate.shared.isUpNextButtonEnabled = true
        CPNowPlayingTemplate.shared.upNextTitle = String(localized: "carplay.now_playing.view_album")

        // Clear existing album items before recreating tabs
        albumItemsByFilter.removeAll()
        libraryTemplates.removeAll()
        albumDetailTemplate = nil
        albumDetailAlbum = nil
        albumDetailNeedsRefresh = false
        playbackIndicatorRefreshPending = false

        // Create tabs for different filters (it appears the carplay max is 4)
        let libraryTemplate = makeLibraryTemplate(filter: FilterOption.library)
        let latestTemplate = makeLibraryTemplate(filter: FilterOption.latestAdded)
        let recentTemplate = makeLibraryTemplate(filter: FilterOption.recentlyPlayed)
        let offlineTemplate = makeLibraryTemplate(filter: FilterOption.offline)
        let templates = [recentTemplate, libraryTemplate, latestTemplate, offlineTemplate]

        // Create the tab bar with all the templates
        let tabBar = CPTabBarTemplate(templates: templates)
        hasReceivedInitialTabSelection = false
        tabBar.delegate = self
        self.tabBarTemplate = tabBar
        lastPlaybackIndicatorState = currentPlaybackIndicatorState

        // Set it as the root template
        interfaceController?.setRootTemplate(tabBar, animated: true) { _, _ in
            // =============================================================
            // TODO: should this be removed? (doesn't really work in real life)
            // restore previously selected tab using iOS 17+ select() method after template is set
            /*
            // NOTE: device-specific logic
            if #available(iOS 17.0, *) {
                if let savedFilterName = UserDefaults.standard.string(forKey: "carPlaySelectedFilter") {
                    // Find the template with matching title
                    if let selectedTemplate = templates.first(where: { $0.title == savedFilterName }) {
                        tabBar.select(selectedTemplate)
                    }
                }
            }
            */
            // =============================================================
        }
    }

    private func makeLibraryTemplate(filter: FilterOption) -> CPListTemplate {
        let template = CPListTemplate(
            title: filter.localizedString,
            sections: sections(for: filter)
        )

        // NOTE: device-specific logic
        if #available(iOS 26.0, *) {
            template.tabTitle = ""
        } else {
            template.tabTitle = filter.localizedString
        }
        template.tabImage = UIImage(systemName: filter.icon)
        libraryTemplates[filter] = template

        return template
    }

    private func sections(for filter: FilterOption) -> [CPListSection] {
        let albums = albumStateManager.getFilteredAlbums(
            filter: filter.rawValue
        )

        let shouldUseAlphabeticalSections = (filter == .library || filter == .offline)

        if shouldUseAlphabeticalSections {
            let grouped = Dictionary(grouping: albums) { album -> String in
                let firstChar = album.artistName.prefix(1).uppercased()
                if firstChar.rangeOfCharacter(from: .letters) != nil {
                    return firstChar
                } else {
                    return "#"
                }
            }

            let sortedSections = grouped.sorted { $0.key < $1.key }

            // This adds the "Random Album" row as the first section for Library tab only
            // =============================================================
            var allSections: [CPListSection] = []
            if filter == .library, !albums.isEmpty {
                let randomItem = CPListItem(text: String(localized: "library.random_album"), detailText: nil)
                randomItem.setImage(createPlaceholderImage(icon: "dice"))
                randomItem.handler = { [weak self] _, completion in
                    guard let self = self, let randomAlbum = albums.randomElement() else {
                        completion()
                        return
                    }
                    self.handleAlbumSelection(randomAlbum)
                    completion()
                }
                allSections.append(CPListSection(items: [randomItem]))
            }
            // =============================================================

            // Maps the sections so that the letters are read for each letter for the CPListSection
            allSections += sortedSections.map { letter, albumsInSection in
                let items = albumsInSection.map { album in
                    createAlbumItem(album, filter: filter)
                }
                return CPListSection(items: items, header: letter, sectionIndexTitle: letter)
            }

            return allSections
        }

        if filter == .recentlyPlayed {
            return recentlyPlayedSections(albums: albums)
        }

        let items = albums.map { album in
            createAlbumItem(album, filter: filter)
        }
        return [CPListSection(items: items)]
    }

    private func recentlyPlayedSections(albums: [Album]) -> [CPListSection] {
        let items = albums.map { album in
            createAlbumItem(album, filter: .recentlyPlayed)
        }

        return [CPListSection(items: items)]
    }

    private func apply(_ change: CarPlayDataChange) {
        switch change {
        case .recentlyPlayed:
            refreshListTemplates(for: [.recentlyPlayed])
        case .downloads:
            updateSongAccessories()
        case .library:
            refreshListTemplates(for: [.library, .latestAdded, .recentlyPlayed])
            refreshOpenAlbumDetailIfAlbumChanged()
        case .offline:
            refreshListTemplates(for: [.offline])
        case .albumMetadata(let albumId):
            refreshOpenAlbumDetail(ifAlbumId: albumId)
        }
    }

    private func refreshOpenAlbumDetailIfAlbumChanged() {
        guard let currentAlbum = albumDetailAlbum,
              let latestAlbum = albumStateManager.albums.first(where: { $0.id == currentAlbum.id }),
              latestAlbum != currentAlbum else { return }

        refreshOpenAlbumDetail()
    }

    private func refreshListTemplates(for filters: [FilterOption]) {
        for filter in filters {
            albumItemsByFilter[filter] = nil
            guard let template = libraryTemplates[filter] else { continue }
            // CarPlay templates are snapshots; reload the tab in place.
            template.updateSections(sections(for: filter))
        }
    }

    private func createAlbumItem(_ album: Album, filter: FilterOption) -> CPListItem {
        let item = CPListItem(text: album.name, detailText: album.artistName)
        item.playingIndicatorLocation = .leading

        // Store album item for playback state updates
        // (append to array to track multiple instances across tabs)
        var itemsByAlbum = albumItemsByFilter[filter] ?? [:]
        itemsByAlbum[album.id, default: []].append(item)
        albumItemsByFilter[filter] = itemsByAlbum

        // Set initial playing state if current song belongs to this album
        if let currentSong = audioPlayer.currentSong,
           currentSong.albumId == album.id,
           audioPlayer.isPlaying {
            item.isPlaying = true
        }

        let localUrl = downloadManager.getAlbumArtUrl(for: album.id)
        let localUrlIfExists = FileManager.default.fileExists(atPath: localUrl.path) ? localUrl : nil

        if let cachedImage = imageCache.getCachedImage(localUrl: localUrlIfExists, remoteUrlString: album.imageUrl) {
            item.setImage(cachedImage)
        } else if let localUrl = localUrlIfExists, let image = imageCache.loadLocalImageSync(from: localUrl) {
            item.setImage(image)
        } else {
            item.setImage(createPlaceholderImage())

            Task {
                let image = await imageCache.loadImage(
                    localUrl: localUrlIfExists,
                    remoteUrlString: album.imageUrl,
                    saveToUrl: nil
                )

                await MainActor.run {
                    if let image = image {
                        item.setImage(image)
                    }
                }
            }
        }

        item.handler = { [weak self] _, completion in
            self?.handleAlbumSelection(album)
            completion()
        }

        return item
    }

    private func handleAlbumSelection(_ album: Album) {
        cancelPendingNowPlayingNavigation()

        let songs = searchManager.getSongsForAlbum(album.id).sortedByTrack()
        showAlbumDetail(album: album, songs: songs)
    }

    private func showAlbumDetail(album: Album, songs: [Song]) {
        let template = CPListTemplate(
            title: album.name,
            sections: makeAlbumDetailSections(album: album, songs: songs)
        )
        albumDetailTemplate = template
        albumDetailAlbum = album
        albumDetailNeedsRefresh = false
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    private func makeAlbumDetailSections(album: Album, songs: [Song]) -> [CPListSection] {
        // Clear previous song items when showing or refreshing an album.
        songItems.removeAll()

        let hasMultipleDiscs = album.hasMultipleDiscs(songs: songs)

        var detailParts: [String] = []
        if let year = album.year {
            detailParts.append(String(year))
        }
        detailParts.append("\(songs.count) \(String(localized: "general.tracks"))")
        detailParts.append("\(songs.totalMinutes) \(String(localized: "album.minutes"))")
        let detailText = detailParts.joined(separator: " · ")

        let playAllItem = CPListItem(
            text: "▶ \(String(localized: "album.play"))",
            detailText: detailText
        )
        playAllItem.playingIndicatorLocation = .leading

        if let currentSong = audioPlayer.currentSong,
           currentSong.albumId == album.id,
           audioPlayer.isPlaying {
            playAllItem.isPlaying = true
        }

        let localUrl = downloadManager.getAlbumArtUrl(for: album.id)
        let localUrlIfExists = FileManager.default.fileExists(atPath: localUrl.path) ? localUrl : nil

        if let cachedImage = imageCache.getCachedImage(localUrl: localUrlIfExists, remoteUrlString: album.imageUrl) {
            playAllItem.setImage(cachedImage)
        } else if let localUrl = localUrlIfExists, let image = imageCache.loadLocalImageSync(from: localUrl) {
            playAllItem.setImage(image)
        } else {
            playAllItem.setImage(createPlaceholderImage())

            Task {
                let image = await imageCache.loadImage(
                    localUrl: localUrlIfExists,
                    remoteUrlString: album.imageUrl,
                    saveToUrl: nil
                )

                await MainActor.run {
                    if let image = image {
                        playAllItem.setImage(image)
                    }
                }
            }
        }

        playAllItem.handler = { [weak self] _, completion in
            guard let self = self else {
                completion()
                return
            }

            guard let firstSong = songs.first else {
                completion()
                return
            }

            self.beginPlayback(
                songs: songs,
                startIndex: 0,
                song: firstSong,
                item: playAllItem,
                completion: completion
            )
        }

        var sections: [CPListSection] = []

        if hasMultipleDiscs {
            // First section with Play button only
            sections.append(CPListSection(items: [playAllItem]))

            // Group songs by disc
            let groupedByDisc = album.groupedByDisc(songs: songs)
            let sortedDiscNumbers = album.sortedDiscNumbers(songs: songs)

            // Create section for each disc
            for discNumber in sortedDiscNumbers {
                guard let discSongs = groupedByDisc[discNumber] else { continue }

                let discItems = discSongs.map { song -> CPListItem in
                    let trackNumber = song.trackNumber ?? 1
                    let item = CPListItem(
                        text: "\(trackNumber). \(song.name)",
                        detailText: song.artistName
                    )
                    createSongItemHandler(for: song, in: songs, item: item)
                    return item
                }

                let discSection = CPListSection(items: discItems, header: "\(String(localized: "general.disc")) \(discNumber)", sectionIndexTitle: nil)
                sections.append(discSection)
            }
        } else {
            // Single disc, use normal setup
            let items = songs.enumerated().map { index, song -> CPListItem in
                let item = CPListItem(
                    text: "\(index + 1). \(song.name)",
                    detailText: song.artistName
                )
                createSongItemHandler(for: song, in: songs, item: item)
                return item
            }

            let allItems = [playAllItem] + items
            sections.append(CPListSection(items: allItems))
        }

        return sections
    }

    private func refreshOpenAlbumDetail(ifAlbumId albumId: String? = nil) {
        guard let template = albumDetailTemplate,
              let currentAlbum = albumDetailAlbum,
              albumId == nil || albumId == currentAlbum.id else { return }

        guard interfaceController?.topTemplate === template else {
            albumDetailNeedsRefresh = true
            return
        }

        guard pendingSelectionSongId == nil else {
            albumDetailNeedsRefresh = true
            return
        }

        let latestAlbum = albumStateManager.albums.first(where: { $0.id == currentAlbum.id }) ?? currentAlbum
        let songs = searchManager.getSongsForAlbum(latestAlbum.id).sortedByTrack()
        albumDetailAlbum = latestAlbum
        let sections = makeAlbumDetailSections(album: latestAlbum, songs: songs)
        template.updateSections(sections)
        albumDetailNeedsRefresh = false
    }

    private func createSongItemHandler(for song: Song, in songs: [Song], item: CPListItem) {
        item.playingIndicatorLocation = .trailing

        // Store the item for later playback state updates
        songItems[song.id] = item
        updateAccessory(for: song, item: item)

        // Update playing state if this is the current song
        if audioPlayer.currentSong?.id == song.id && audioPlayer.isPlaying {
            item.isPlaying = true
        }

        item.handler = { [weak self] _, completion in
            guard let self = self else {
                completion()
                return
            }

            if self.audioPlayer.currentSong?.id == song.id {
                self.cancelPendingNowPlayingNavigation()
                self.navigateToNowPlaying()
                completion()
                return
            }

            self.beginPlayback(
                songs: songs,
                startIndex: songs.firstIndex(where: { $0.id == song.id }) ?? 0,
                song: song,
                item: item,
                completion: completion
            )
        }
    }

    private func beginPlayback(
        songs: [Song],
        startIndex: Int,
        song: Song,
        item: CPListItem,
        completion: @escaping () -> Void
    ) {
        finishPendingSelection()

        let needsFetch = !downloadManager.isCached(songId: song.id)
        if needsFetch {
            // Keep the row's completion pending so CarPlay shows its native fetch spinner.
            pendingSelectionCompletion = completion
            pendingSelectionSongId = song.id
            item.accessoryType = .none
            item.setAccessoryImage(nil)
        }

        playSongs(songs, startIndex: startIndex)

        if !needsFetch {
            completion()
        }
    }

    private func handlePendingSelectionState() {
        guard let songId = pendingSelectionSongId else { return }

        if audioPlayer.playbackPreparationFailed {
            cancelPendingNowPlayingNavigation()
            finishPendingSelection()
        } else if audioPlayer.isPlaybackPrepared {
            if audioPlayer.currentSong?.id != songId {
                cancelPendingNowPlayingNavigation()
            }
            finishPendingSelection()
        } else if !audioPlayer.isLoading {
            cancelPendingNowPlayingNavigation()
            finishPendingSelection()
        }
    }

    private func finishPendingSelection() {
        guard let completion = pendingSelectionCompletion else { return }

        pendingSelectionCompletion = nil
        pendingSelectionSongId = nil
        updateSongAccessories()
        completion()

        if playbackIndicatorRefreshPending {
            playbackIndicatorRefreshPending = false
            refreshPlaybackIndicatorsIfNeeded()
        } else if albumDetailNeedsRefresh {
            refreshOpenAlbumDetail()
        }
    }

    private func cancelPendingSelection() {
        pendingSelectionCompletion?()
        pendingSelectionCompletion = nil
        pendingSelectionSongId = nil
    }

    private func updateSongAccessories() {
        for (songId, item) in songItems {
            // Leave the fetching row alone so its system spinner is not replaced early.
            guard songId != pendingSelectionSongId else { continue }
            updateAccessory(for: songId, item: item)
        }
    }

    private func updateAccessory(for song: Song, item: CPListItem) {
        updateAccessory(for: song.id, item: item)
    }

    private func updateAccessory(for songId: String, item: CPListItem) {
        item.setAccessoryImage(nil)
        item.accessoryType = downloadManager.isCached(songId: songId) ? .none : .cloud
    }

    private func cancelPendingNowPlayingNavigation() {
        shouldNavigateToNowPlayingOnStart = false
        navigationOriginTemplate = nil
    }

    private func navigateToNowPlaying() {
        guard audioPlayer.currentSong != nil else { return }
        guard interfaceController?.topTemplate !== CPNowPlayingTemplate.shared else { return }
        let stack = interfaceController?.templates ?? []
        if stack.contains(where: { $0 === CPNowPlayingTemplate.shared }) {
            interfaceController?.popTemplate(animated: true, completion: nil)
        } else {
            interfaceController?.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
        }
    }

    private func playSongs(_ songs: [Song], startIndex: Int) {
        // Navigate once playback starts, unless the user leaves this screen first.
        shouldNavigateToNowPlayingOnStart = true
        navigationOriginTemplate = interfaceController?.topTemplate

        audioPlayer.play(queue: songs, startIndex: startIndex)
    }

    private func addObservers() {
        CPNowPlayingTemplate.shared.add(self)

        let libraryChanges = Publishers.Merge4(
            downloadManager.recentlyPlayedPublisher
                .dropFirst()
                .map { _ in CarPlayDataChange.recentlyPlayed }
                .eraseToAnyPublisher(),
            downloadManager.downloadStatePublisher
                .map { _ in CarPlayDataChange.downloads }
                .eraseToAnyPublisher(),
            albumStateManager.$albums
                .dropFirst()
                .map { _ in CarPlayDataChange.library }
                .eraseToAnyPublisher(),
            albumStateManager.$offlineAlbums
                .dropFirst()
                .map { _ in CarPlayDataChange.offline }
                .eraseToAnyPublisher()
        )

        dataObserver = Publishers.Merge(
            libraryChanges,
            searchManager.albumMetadataPublisher
                .map { CarPlayDataChange.albumMetadata($0) }
                .eraseToAnyPublisher()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] change in
            self?.apply(change)
        }

        // Single playback stream keeps rows, pending completions, and navigation in sync.
        playbackObserver = Publishers.CombineLatest4(
            audioPlayer.$isPlaying,
            audioPlayer.$isLoading,
            audioPlayer.$isPlaybackPrepared,
            audioPlayer.$currentSong
        )
        .combineLatest(audioPlayer.$playbackPreparationFailed)
        .receive(on: RunLoop.main)
        .dropFirst()
        .sink { [weak self] _ in
            guard let self else { return }
            self.updatePlayingState()
            self.handlePendingSelectionState()

            if self.audioPlayer.playbackPreparationFailed {
                self.cancelPendingNowPlayingNavigation()
                return
            }

            guard self.audioPlayer.isPlaying,
                  self.audioPlayer.isPlaybackPrepared,
                  self.shouldNavigateToNowPlayingOnStart,
                  self.audioPlayer.currentSong != nil else { return }

            let origin = self.navigationOriginTemplate
            self.cancelPendingNowPlayingNavigation()

            if let origin {
                guard self.interfaceController?.topTemplate === origin else { return }
            }

            Task { @MainActor in
                self.navigateToNowPlaying()
            }
        }
    }

    private var currentPlaybackIndicatorState: PlaybackIndicatorState {
        let isPlaying = audioPlayer.isPlaying
        return PlaybackIndicatorState(
            isPlaying: isPlaying,
            songId: isPlaying ? audioPlayer.currentSong?.id : nil,
            albumId: isPlaying ? audioPlayer.currentSong?.albumId : nil
        )
    }

    private func updatePlayingState() {
        guard pendingSelectionSongId == nil else {
            playbackIndicatorRefreshPending = true
            return
        }
        refreshPlaybackIndicatorsIfNeeded()
    }

    private func refreshPlaybackIndicatorsIfNeeded() {
        let state = currentPlaybackIndicatorState
        guard state != lastPlaybackIndicatorState else { return }
        lastPlaybackIndicatorState = state

        // CarPlay only initializes the Now Playing indicator when rows are
        // installed, so rebuild sections instead of mutating existing items.
        if albumDetailTemplate != nil {
            refreshOpenAlbumDetail()
        }
        refreshListTemplates(for: FilterOption.allCases)
    }
}

extension CarPlayTemplateManager: CPTabBarTemplateDelegate {
    func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        // CarPlay calls this once for the default tab when the tab bar is presented.
        if hasReceivedInitialTabSelection {
            cancelPendingNowPlayingNavigation()
        } else {
            hasReceivedInitialTabSelection = true
        }

        // Save the selected tab by its title (filter name)
        if let listTemplate = selectedTemplate as? CPListTemplate {
            UserDefaults.standard.set(listTemplate.title, forKey: "carPlaySelectedFilter")
        }
    }
}

extension CarPlayTemplateManager: CPInterfaceControllerDelegate {
    nonisolated func templateWillAppear(_ template: CPTemplate, animated: Bool) {
        // TODO: handle this (template will appear)
    }

    nonisolated func templateDidAppear(_ template: CPTemplate, animated: Bool) {
        Task { @MainActor in
            guard let albumDetailTemplate = self.albumDetailTemplate,
                  template === albumDetailTemplate,
                  self.albumDetailNeedsRefresh else { return }
            self.refreshOpenAlbumDetail()
        }
    }

    nonisolated func templateWillDisappear(_ template: CPTemplate, animated: Bool) {
        // TODO: handle this (template will disappear)
    }

    nonisolated func templateDidDisappear(_ template: CPTemplate, animated: Bool) {
        Task { @MainActor in
            guard let albumDetailTemplate = self.albumDetailTemplate,
                  template === albumDetailTemplate,
                  self.interfaceController?.topTemplate === self.tabBarTemplate else { return }

            self.albumDetailTemplate = nil
            self.albumDetailAlbum = nil
            self.albumDetailNeedsRefresh = false
        }
    }
}

extension CarPlayTemplateManager: CPNowPlayingTemplateObserver {
    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor in
            guard let albumId = self.audioPlayer.currentSong?.albumId,
                  let album = self.albumStateManager.albums.first(where: { $0.id == albumId }) else { return }
            self.handleAlbumSelection(album)
        }
    }

    nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        // Could implement artist view here
    }
}
