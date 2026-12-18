import Foundation

/// The composition root: builds every service exactly once and wires their
/// dependencies explicitly. Nothing else constructs services.
///
/// `AppDelegate` creates the environment at launch, before any scene connects,
/// so a CarPlay cold launch (no phone UI) gets the same fully built graph.
@MainActor
final class AppEnvironment {
    /// The environment for this process. UIKit instantiates scene delegates
    /// (CarPlay) itself, so they read it here; everything else receives its
    /// dependencies through initializers or the SwiftUI environment.
    private(set) static var current: AppEnvironment?

    let settings: AppSettings
    let accounts: AccountStore
    let musicService: MusicService
    let libraryIndex: LibraryIndex
    let mediaStore: MediaStore
    let artworkLoader: ArtworkLoader
    let downloader: Downloader
    let library: LibraryStore
    let themeManager: ThemeManager
    let equalizer: Equalizer
    let networkMonitor: NetworkMonitor
    let player: PlaybackCoordinator
    let session: AppSession
    private let lifecycleMonitor: AppLifecycleMonitor

    init(settings: AppSettings = AppSettings(),
         sources: [SourceType: any MusicSource] = [.jellyfin: JellyfinSource(), .navidrome: NavidromeSource()],
         credentials: any CredentialStoring = KeychainCredentialStore(),
         storageRoot: URL = SharedStorage.storageRoot(),
         downloadConfiguration: URLSessionConfiguration? = nil) {
        self.settings = settings
        accounts = AccountStore(settings: settings, credentials: credentials)
        musicService = MusicService(sources: sources, settings: settings)

        // The sign-in saved before accounts existed becomes the first account,
        // and its library moves into that account's folder.
        if let adopted = accounts.adoptLegacySignInIfNeeded() {
            SharedStorage.moveLegacyLibrary(from: storageRoot, into: SharedStorage.accountRoot(adopted.id, storageRoot: storageRoot))
            settings.setActiveAccount(adopted.id)
        }

        // The active account, if it's still signed in.
        var initial: (account: Account, session: SourceSession)?
        if let id = settings.activeAccountID,
           let account = accounts.account(id: id),
           let session = accounts.session(for: id),
           musicService.canRestore(session, sourceType: account.sourceType) {
            initial = (account, session)
        }
        settings.setActiveAccount(initial?.account.id)
        let root = initial.map { SharedStorage.accountRoot($0.account.id, storageRoot: storageRoot) }
            ?? AppSession.signedOutRoot(storageRoot: storageRoot)

        let corruptFiles = CorruptFileSignal()
        mediaStore = MediaStore(rootDirectory: root, corruptFiles: corruptFiles)
        libraryIndex = LibraryIndex(storageDirectory: initial == nil ? nil : root, corruptFiles: corruptFiles)
        if let initial {
            musicService.activate(initial.account, session: initial.session)
        }
        artworkLoader = ArtworkLoader(mediaStore: mediaStore, musicService: musicService)
        downloader = Downloader(musicService: musicService, mediaStore: mediaStore, configuration: downloadConfiguration)
        library = LibraryStore(
            musicService: musicService,
            mediaStore: mediaStore,
            downloader: downloader,
            artworkLoader: artworkLoader,
            libraryIndex: libraryIndex,
            settings: settings,
            corruptFiles: corruptFiles
        )
        artworkLoader.artworkRevision = { [library] in library.album(id: $0)?.artworkRevision }
        themeManager = ThemeManager(settings: settings)
        equalizer = Equalizer(settings: settings)
        lifecycleMonitor = AppLifecycleMonitor()
        networkMonitor = NetworkMonitor()
        player = PlaybackCoordinator(
            engine: SFBPlaybackEngine(equalizerNode: equalizer.node),
            session: AudioSessionController(),
            media: library,
            nowPlaying: NowPlayingController(artworkLoader: artworkLoader),
            remoteCommands: RemoteCommandController(),
            persistence: PlaybackPersistence(settings: settings),
            settings: settings,
            lifecycleEvents: lifecycleMonitor.events
        )
        session = AppSession(
            accounts: accounts, settings: settings, musicService: musicService, mediaStore: mediaStore,
            libraryIndex: libraryIndex, artworkLoader: artworkLoader, downloader: downloader,
            library: library, player: player, storageRoot: storageRoot
        )
    }

    /// Builds the process-wide environment. Called once by `AppDelegate`.
    static func bootstrap() -> AppEnvironment {
        if let current { return current }
        let environment = AppEnvironment()
        current = environment
        return environment
    }

    func makeCarPlayCoordinator() -> CarPlayCoordinator {
        CarPlayCoordinator(
            musicService: musicService,
            library: library,
            player: player,
            artworkLoader: artworkLoader
        )
    }

    func makePlayMediaHandler() -> MainAppPlayMediaHandler {
        MainAppPlayMediaHandler(libraryIndex: libraryIndex, player: player)
    }
}
