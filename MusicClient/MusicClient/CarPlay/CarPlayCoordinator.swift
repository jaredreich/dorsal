import CarPlay
import Foundation

/// Runs the CarPlay interface: connection lifecycle, the tab bar, pushed album
/// and letter lists, navigation to Now Playing, and playback requests made
/// from CarPlay.
///
/// CarPlay is a presentation layer: it reads the library and the playback
/// snapshot and sends playback commands; it never decides playback policy.
@MainActor
final class CarPlayCoordinator: NSObject {
    /// A playback request made by tapping a row.
    private struct PendingRequest {
        /// The playback selection this request made. A different selection
        /// means the request was superseded.
        let selection: Int
        /// Releases the row's spinner. Nil once called, or when the song was
        /// cached and no spinner was shown.
        var completion: (() -> Void)?
        /// The song whose row shows the spinner (song rows only).
        let spinnerSongID: String?
        /// The template the request was made from.
        weak var origin: CPTemplate?
        /// Open Now Playing when playback starts, if the user is still on
        /// `origin`.
        var opensNowPlaying: Bool
    }

    private enum PushedContent {
        case album(Album)
        case letter(String, filter: FilterOption)
    }

    private struct Pushed {
        let template: CPListTemplate
        var content: PushedContent
    }

    private enum Change {
        case library(LibraryChange)
        case playback
        case authentication
    }

    private static let tabOrder: [FilterOption] = [.recentlyPlayed, .library, .latestAdded, .offline]

    private let musicService: MusicService
    private let library: LibraryStore
    private let player: PlaybackCoordinator
    private let renderer: CarPlayRenderer

    private var interfaceController: CPInterfaceController?
    private var tabBar: CPTabBarTemplate?
    private var tabs: [(filter: FilterOption, template: CPListTemplate)] = []
    private var pushed: [ObjectIdentifier: Pushed] = [:]
    private var observationTasks: [Task<Void, Never>] = []
    private var isRefreshScheduled = false
    private var hasReceivedInitialTabSelection = false
    private var isObservingNowPlaying = false
    private var pendingRequest: PendingRequest?
    /// Open Now Playing when playback starts after connecting, unless the user
    /// navigates first.
    private var opensNowPlayingAfterConnect = false

    init(musicService: MusicService, library: LibraryStore, player: PlaybackCoordinator, artworkLoader: ArtworkLoader) {
        self.musicService = musicService
        self.library = library
        self.player = player
        renderer = CarPlayRenderer(artworkLoader: artworkLoader)
        super.init()
    }

    // MARK: - Lifecycle

    func connect(_ interfaceController: CPInterfaceController) {
        let state = UIApplication.shared.applicationState.rawValue
        Log.carplay.notice("Connected (app state \(state), signed in: \(self.musicService.isAuthenticated))")
        self.interfaceController = interfaceController
        interfaceController.delegate = self
        opensNowPlayingAfterConnect = true

        // Build from current state before subscribing, so no initial update
        // can reset the root.
        setUpRoot(animated: true)
        startObserving()

        // Registered once per connection; removed on disconnect.
        CPNowPlayingTemplate.shared.add(self)
        isObservingNowPlaying = true

        // Activates the session and prepares the last song paused, unless the
        // phone is already playing. Never autoplays.
        player.carPlayConnected()
    }

    func disconnect() {
        Log.carplay.notice("Disconnected")
        if isObservingNowPlaying {
            CPNowPlayingTemplate.shared.remove(self)
            isObservingNowPlaying = false
        }
        player.persistNow()
        player.carPlayDisconnected()
        observationTasks.forEach { $0.cancel() }
        observationTasks = []
        finishPendingRequest()
        tabs = []
        pushed = [:]
        tabBar = nil
        renderer.forgetAll()
        interfaceController = nil
    }

    private func startObserving() {
        let (changes, continuation) = AsyncStream<Change>.makeStream()
        let libraryChanges = library.changes.stream()
        let snapshots = player.snapshots.stream()
        let authentication = musicService.authenticationChanges.stream()
        observationTasks = [
            Task { for await change in libraryChanges { continuation.yield(.library(change)) } },
            Task { for await _ in snapshots { continuation.yield(.playback) } },
            Task { for await _ in authentication { continuation.yield(.authentication) } },
            Task { [weak self] in
                for await change in changes {
                    self?.handle(change)
                }
            },
        ]
    }

    private func handle(_ change: Change) {
        switch change {
        case .authentication:
            // Signing in or out on the phone is a session change: rebuild the root.
            setUpRoot(animated: true)
        case .playback:
            resolvePendingRequest()
            openNowPlayingAfterConnectIfNeeded()
            scheduleRefresh()
        case .library:
            scheduleRefresh()
        }
    }

    // MARK: - Root

    private var limits: CarPlayLimits {
        CarPlayLimits(maximumItemCount: Int(CPListTemplate.maximumItemCount),
                      maximumSectionCount: Int(CPListTemplate.maximumSectionCount))
    }

    private func setUpRoot(animated: Bool) {
        finishPendingRequest()
        tabs = []
        pushed = [:]
        renderer.forgetAll()
        hasReceivedInitialTabSelection = false

        guard musicService.isAuthenticated else {
            tabBar = nil
            let template = renderer.makeTemplate(CarPlayModelBuilder.signedOut()) { _, completion in completion() }
            interfaceController?.setRootTemplate(template, animated: animated, completion: nil)
            return
        }

        // Local data only; CarPlay never fetches from the server.
        library.loadCachedAlbums()

        CPNowPlayingTemplate.shared.isUpNextButtonEnabled = true
        CPNowPlayingTemplate.shared.upNextTitle = String(localized: "carplay.now_playing.view_album")

        let playing = CarPlayPlaying(player.snapshot)
        tabs = Self.tabOrder.map { filter in
            let template = renderer.makeTemplate(tabModel(filter, playing: playing)) { [weak self] row, completion in
                self?.select(row, completion: completion)
            }
            if #available(iOS 26.0, *) {
                template.tabTitle = ""
            } else {
                template.tabTitle = filter.localizedString
            }
            template.tabImage = UIImage(systemName: filter.icon)
            return (filter, template)
        }

        let tabBar = CPTabBarTemplate(templates: tabs.map(\.template))
        tabBar.delegate = self
        self.tabBar = tabBar
        interfaceController?.setRootTemplate(tabBar, animated: animated, completion: nil)
    }

    // MARK: - Models

    private func tabModel(_ filter: FilterOption, playing: CarPlayPlaying) -> CarPlayListModel {
        CarPlayModelBuilder.tab(filter, albums: library.filteredAlbums(for: filter), playing: playing, limits: limits)
    }

    private func model(for content: PushedContent, playing: CarPlayPlaying) -> CarPlayListModel {
        switch content {
        case .album(let album):
            let current = library.album(id: album.id) ?? album
            return CarPlayModelBuilder.albumDetail(
                current,
                songs: library.songs(forAlbumID: current.id).sortedByTrack(),
                playing: playing,
                isCached: { [library] in library.isCached(songID: $0) },
                pendingSongID: pendingRequest?.completion != nil ? pendingRequest?.spinnerSongID : nil,
                limits: limits
            )
        case .letter(let letter, let filter):
            return CarPlayModelBuilder.letterList(letter, albums: library.filteredAlbums(for: filter), playing: playing, limits: limits)
        }
    }

    // MARK: - Refreshing

    /// Coalesces changes delivered together into one refresh.
    private func scheduleRefresh() {
        guard !isRefreshScheduled else { return }
        isRefreshScheduled = true
        Task { [weak self] in
            await Task.yield()
            guard let self else { return }
            self.isRefreshScheduled = false
            self.refresh()
        }
    }

    private func refresh() {
        guard tabBar != nil else { return }
        let playing = CarPlayPlaying(player.snapshot)
        for (filter, template) in tabs {
            refreshTab(filter, template, playing: playing)
        }
        for (key, entry) in pushed {
            if case .album(let album) = entry.content, let current = library.album(id: album.id) {
                pushed[key]?.content = .album(current)
            }
            refreshPushed(entry.template, playing: playing)
        }
    }

    /// Section replacement only works on templates CarPlay is displaying.
    /// Hidden templates keep their old rows (and any in-place changes are held
    /// for the next visible refresh).
    private func refreshTab(_ filter: FilterOption, _ template: CPListTemplate,
                            playing: CarPlayPlaying, forceVisible: Bool = false) {
        let isVisible = forceVisible
            || (interfaceController?.topTemplate === tabBar && tabBar?.selectedTemplate === template)
        renderer.update(template, to: tabModel(filter, playing: playing),
                        allowReplacingSections: isVisible, onSelect: selectionHandler)
    }

    /// Pushed lists replace their sections only while on top and not showing
    /// a spinner; otherwise that waits until they're visible again (in-place
    /// changes still apply).
    private func refreshPushed(_ template: CPListTemplate, playing: CarPlayPlaying, forceVisible: Bool = false) {
        guard let entry = pushed[ObjectIdentifier(template)] else { return }
        let isVisible = forceVisible || interfaceController?.topTemplate === template
        let hasSpinner = pendingRequest?.completion != nil && pendingRequest?.origin === template
        renderer.update(template, to: model(for: entry.content, playing: playing),
                        allowReplacingSections: isVisible && !hasSpinner, onSelect: selectionHandler)
    }

    private func refreshVisibleTab(_ template: CPTemplate? = nil, playing: CarPlayPlaying) {
        guard let selected = (template ?? tabBar?.selectedTemplate) as? CPListTemplate,
              let tab = tabs.first(where: { $0.template === selected }) else { return }
        refreshTab(tab.filter, selected, playing: playing, forceVisible: true)
    }

    private var selectionHandler: CarPlayRenderer.SelectionHandler {
        { [weak self] row, completion in self?.select(row, completion: completion) }
    }

    // MARK: - Selection

    private func select(_ row: CarPlayRow, completion: @escaping () -> Void) {
        switch row.kind {
        case .album(let albumID):
            if let album = library.album(id: albumID) {
                push(.album(album))
            }
            completion()

        case .letter(let letter, let filter):
            push(.letter(letter, filter: filter))
            completion()

        case .randomAlbum:
            if let album = library.filteredAlbums(for: .library).randomElement() {
                push(.album(album))
            }
            completion()

        case .playAlbum(let albumID):
            let songs = library.songs(forAlbumID: albumID).sortedByTrack()
            guard !songs.isEmpty else {
                completion()
                return
            }
            beginPlayback(songs, startIndex: 0, spinnerSongID: nil, completion: completion)

        case .song(let songID, let albumID):
            switch CarPlaySongTap.evaluate(songID: songID, snapshot: player.snapshot) {
            case .showNowPlaying:
                cancelPendingNavigation()
                navigateToNowPlaying()
                completion()
                return
            case .resumeAndShowNowPlaying:
                cancelPendingNavigation()
                finishPendingRequest()
                player.resume()
                navigateToNowPlaying()
                completion()
                return
            case .play:
                break
            }
            let songs = library.songs(forAlbumID: albumID).sortedByTrack()
            guard let index = songs.firstIndex(where: { $0.id == songID }) else {
                completion()
                return
            }
            beginPlayback(songs, startIndex: index, spinnerSongID: songID, completion: completion)

        case .message:
            completion()
        }
    }

    private func push(_ content: PushedContent) {
        cancelPendingNavigation()
        let template = renderer.makeTemplate(model(for: content, playing: CarPlayPlaying(player.snapshot)), onSelect: selectionHandler)
        pushed[ObjectIdentifier(template)] = Pushed(template: template, content: content)
        interfaceController?.pushTemplate(template, animated: true, completion: nil)
    }

    // MARK: - Playback requests

    private func beginPlayback(_ songs: [Song], startIndex: Int, spinnerSongID: String?, completion: @escaping () -> Void) {
        finishPendingRequest()
        opensNowPlayingAfterConnect = false

        let needsDownload = !library.isCached(songID: songs[startIndex].id)
        let origin = interfaceController?.topTemplate
        player.play(queue: songs, startIndex: startIndex)

        // Keep the row's completion pending while the song downloads so CarPlay
        // shows its native spinner on that row.
        pendingRequest = PendingRequest(
            selection: player.snapshot.selectionID,
            completion: needsDownload ? completion : nil,
            spinnerSongID: needsDownload ? spinnerSongID : nil,
            origin: origin,
            opensNowPlaying: true
        )
        if !needsDownload {
            completion()
        }
        resolvePendingRequest()
        scheduleRefresh()
    }

    /// Resolves the pending request from the playback snapshot: started,
    /// failed, ended paused, or superseded by a newer load.
    private func resolvePendingRequest() {
        guard let request = pendingRequest else { return }
        let outcome = CarPlayRequestOutcome.evaluate(requestSelection: request.selection, snapshot: player.snapshot)
        guard outcome != .waiting else { return }
        let started = outcome == .started

        pendingRequest = nil
        request.completion?()
        if started, request.opensNowPlaying, interfaceController?.topTemplate === request.origin {
            // Push after the row's completion has been delivered.
            Task { @MainActor [weak self] in self?.navigateToNowPlaying() }
        }
        scheduleRefresh()
    }

    /// Releases any spinner without navigating.
    private func finishPendingRequest() {
        guard let request = pendingRequest else { return }
        pendingRequest = nil
        request.completion?()
    }

    private func cancelPendingNavigation() {
        pendingRequest?.opensNowPlaying = false
        opensNowPlayingAfterConnect = false
    }

    private func openNowPlayingAfterConnectIfNeeded() {
        let snapshot = player.snapshot
        guard opensNowPlayingAfterConnect, snapshot.isPlaying, snapshot.isPrepared, snapshot.currentSong != nil else { return }
        opensNowPlayingAfterConnect = false
        Task { @MainActor [weak self] in self?.navigateToNowPlaying() }
    }

    private func navigateToNowPlaying() {
        guard player.currentSong != nil, let interfaceController else { return }
        guard interfaceController.topTemplate !== CPNowPlayingTemplate.shared else { return }
        if interfaceController.templates.contains(where: { $0 === CPNowPlayingTemplate.shared }) {
            interfaceController.popTemplate(animated: true, completion: nil)
        } else {
            interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
        }
    }
}

// MARK: - CarPlay delegates

extension CarPlayCoordinator: CPTabBarTemplateDelegate {
    func tabBarTemplate(_ tabBarTemplate: CPTabBarTemplate, didSelect selectedTemplate: CPTemplate) {
        // CarPlay reports the default tab once when the tab bar appears.
        if hasReceivedInitialTabSelection {
            cancelPendingNavigation()
        } else {
            hasReceivedInitialTabSelection = true
        }
        refreshVisibleTab(selectedTemplate, playing: CarPlayPlaying(player.snapshot))
    }
}

extension CarPlayCoordinator: CPInterfaceControllerDelegate {
    nonisolated func templateDidAppear(_ template: CPTemplate, animated: Bool) {
        Task { @MainActor in
            let playing = CarPlayPlaying(self.player.snapshot)
            if let list = template as? CPListTemplate {
                if self.pushed[ObjectIdentifier(list)] != nil {
                    // Apply anything deferred while this list wasn't visible.
                    self.refreshPushed(list, playing: playing, forceVisible: true)
                } else if let tab = self.tabs.first(where: { $0.template === list }) {
                    self.refreshTab(tab.filter, list, playing: playing, forceVisible: true)
                }
            } else if template === self.tabBar {
                self.refreshVisibleTab(playing: playing)
            }
        }
    }

    nonisolated func templateDidDisappear(_ template: CPTemplate, animated: Bool) {
        Task { @MainActor in
            let key = ObjectIdentifier(template)
            if self.pushed[key] != nil,
               self.interfaceController?.templates.contains(where: { $0 === template }) != true {
                // Popped.
                self.pushed[key] = nil
                self.renderer.forget(template)
            }
            // Whatever was underneath may have missed updates while covered.
            self.scheduleRefresh()
        }
    }
}

extension CarPlayCoordinator: CPNowPlayingTemplateObserver {
    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor in
            // "View Album": open the current song's album.
            guard let albumID = self.player.currentSong?.albumID, let album = self.library.album(id: albumID) else { return }
            self.push(.album(album))
        }
    }

    nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {}
}
