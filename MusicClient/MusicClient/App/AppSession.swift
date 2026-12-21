import Foundation
import Observation

enum AccountSessionAction: Equatable, Sendable {
    case switchTo(UUID)
    case signOut(UUID)
    case remove(UUID)
}

@MainActor
@Observable
final class AppSession {
    enum Activation {
        case activate
        case activateIfNoneActive
        case doNotActivate
    }

    private(set) var isChangingAccount = false

    @ObservationIgnored let accounts: AccountStore

    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let musicService: MusicService
    @ObservationIgnored private let mediaStore: MediaStore
    @ObservationIgnored private let libraryIndex: LibraryIndex
    @ObservationIgnored private let artworkLoader: ArtworkLoader
    @ObservationIgnored private let downloader: Downloader
    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let player: PlaybackCoordinator
    @ObservationIgnored private let storageRoot: URL
    /// Guards account switches from stale async preparation.
    @ObservationIgnored private var activationGeneration = 0

    init(accounts: AccountStore, settings: AppSettings, musicService: MusicService, mediaStore: MediaStore,
         libraryIndex: LibraryIndex, artworkLoader: ArtworkLoader, downloader: Downloader,
         library: LibraryStore, player: PlaybackCoordinator, storageRoot: URL = SharedStorage.storageRoot()) {
        self.accounts = accounts
        self.settings = settings
        self.musicService = musicService
        self.mediaStore = mediaStore
        self.libraryIndex = libraryIndex
        self.artworkLoader = artworkLoader
        self.downloader = downloader
        self.library = library
        self.player = player
        self.storageRoot = storageRoot
    }

    var activeAccount: Account? { musicService.activeAccount }


    func storageRoot(for accountID: UUID) -> URL {
        SharedStorage.accountRoot(accountID, storageRoot: storageRoot)
    }

    static func signedOutRoot(storageRoot: URL) -> URL {
        storageRoot.appendingPathComponent("SignedOut", isDirectory: true)
    }


    @discardableResult
    func signIn(sourceType: SourceType, serverAddress: String, username: String, password: String,
                activation: Activation) async throws -> Account {
        let session = try await musicService.authenticate(sourceType: sourceType, serverAddress: serverAddress,
                                                          username: username, password: password)
        let account = accounts.recordSignIn(sourceType: sourceType, session: session)
        if account.id == musicService.activeAccount?.id {
            musicService.activate(account, session: session)
        } else {
            switch activation {
            case .activate:
                await activate(account, session: session)
            case .activateIfNoneActive where musicService.activeAccount == nil:
                await activate(account, session: session)
            case .activateIfNoneActive, .doNotActivate:
                break
            }
        }
        return account
    }

    func switchTo(_ accountID: UUID) async {
        guard accountID != musicService.activeAccount?.id,
              let account = accounts.account(id: accountID),
              let session = accounts.session(for: accountID),
              musicService.canRestore(session, sourceType: account.sourceType) else { return }
        await activate(account, session: session)
    }

    func signOut(_ accountID: UUID) async {
        if accountID == musicService.activeAccount?.id {
            await activate(nil, session: nil)
        }
        accounts.signOut(accountID)
    }

    func remove(_ accountID: UUID) async {
        if accountID == musicService.activeAccount?.id {
            await activate(nil, session: nil)
        }
        accounts.remove(accountID)
        let root = storageRoot(for: accountID)
        let failure: String? = await Task.detached(priority: .utility) {
            do {
                try FileManager.default.removeItem(at: root)
                return nil
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if let failure {
            Log.app.error("Deleting an account's storage failed: \(failure, privacy: .public)")
        }
    }

    func perform(_ action: AccountSessionAction) async {
        switch action {
        case .switchTo(let accountID):
            await switchTo(accountID)
        case .signOut(let accountID):
            await signOut(accountID)
        case .remove(let accountID):
            await remove(accountID)
        }
    }

    func clearOfflineContent(_ accountID: UUID) {
        if accountID == musicService.activeAccount?.id {
            library.removeAllDownloads()
            library.clearCache()
            library.clearArtworkCache()
            return
        }
        let root = storageRoot(for: accountID)
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: root.appendingPathComponent("songs", isDirectory: true))
        let albums = root.appendingPathComponent("albums", isDirectory: true)
        for file in (try? fileManager.contentsOfDirectory(at: albums, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension == "jpg" {
            try? fileManager.removeItem(at: file)
        }
        settings.clearPinnedAlbums(forAccount: accountID)
    }

    func storageUsage(of accountID: UUID) async -> Int {
        let root = storageRoot(for: accountID)
        return await Task.detached(priority: .utility) {
            Self.directorySize(root)
        }.value
    }

    nonisolated private static func directorySize(_ url: URL) -> Int {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) else {
            return 0
        }
        var total = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += values?.fileSize ?? 0
            }
        }
        return total
    }


    private func activate(_ account: Account?, session: SourceSession?) async {
        activationGeneration += 1
        let generation = activationGeneration
        isChangingAccount = true
        defer {
            if generation == activationGeneration {
                isChangingAccount = false
            }
        }

        Log.app.info("Switching account")
        player.resetForAccountChange()
        downloader.cancelAll()

        let root = account.map { storageRoot(for: $0.id) } ?? Self.signedOutRoot(storageRoot: storageRoot)
        async let preparedMedia = MediaStore.prepareRoot(root)
        let preparedIndex = await libraryIndex.prepareStorageDirectory(account == nil ? nil : root)
        let media = await preparedMedia
        guard generation == activationGeneration else { return }

        settings.setActiveAccount(account?.id)
        mediaStore.applyPreparedRoot(media)
        libraryIndex.applyPreparedStorage(preparedIndex)
        artworkLoader.reset()
        library.reloadForActiveAccount()

        if let account, let session {
            accounts.markUsed(account.id)
            musicService.activate(account, session: session)
            if settings.lastSyncDate == nil {
                Task { [library] in
                    guard !library.isSyncing else { return }
                    try? await library.sync()
                }
            }
        } else {
            musicService.deactivate()
        }
    }
}

extension SharedStorage {
    static func moveLegacyLibrary(from storageRoot: URL, into accountRoot: URL) {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: accountRoot, withIntermediateDirectories: true)
        for name in ["albums", "songs", "albums.json", "songs.json"] {
            let source = storageRoot.appendingPathComponent(name)
            let destination = accountRoot.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: source.path), !fileManager.fileExists(atPath: destination.path) else { continue }
            do {
                try fileManager.moveItem(at: source, to: destination)
            } catch {
                Log.app.error("Moving the existing library failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
