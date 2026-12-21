import Foundation
import Observation

/// A session-boundary action requested from the UI.
enum AccountSessionAction: Equatable, Sendable {
    case switchTo(UUID)
    case signOut(UUID)
    case remove(UUID)
}

/// Switches between accounts. The only place the active account changes.
///
/// Signing in, switching and signing out are session boundaries: nothing
/// dynamic from the previous account survives them. Persistent offline
/// content stays in each account's own folder.
@MainActor
@Observable
final class AppSession {
    enum Activation {
        /// Make the account active.
        case activate
        /// Make it active only when no account is (adding a second account
        /// leaves the current one active).
        case activateIfNoneActive
        /// Record the sign-in without changing the active session. Used when
        /// the caller must dismiss a sheet before activating the account.
        case doNotActivate
    }

    /// True while an account transition is preparing its data or resetting
    /// the session; the root shows a clean loading surface meanwhile.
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
    /// Incremented per transition; an older preparation that finishes after a
    /// newer request must not commit.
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

    // MARK: - Locations

    func storageRoot(for accountID: UUID) -> URL {
        SharedStorage.accountRoot(accountID, storageRoot: storageRoot)
    }

    /// An empty folder the library points at while no account is active.
    static func signedOutRoot(storageRoot: URL) -> URL {
        storageRoot.appendingPathComponent("SignedOut", isDirectory: true)
    }

    // MARK: - Actions

    /// Signs in to a server, remembering the account (an existing one when the
    /// server and user match).
    @discardableResult
    func signIn(sourceType: SourceType, serverAddress: String, username: String, password: String,
                activation: Activation) async throws -> Account {
        let session = try await musicService.authenticate(sourceType: sourceType, serverAddress: serverAddress,
                                                          username: username, password: password)
        let account = accounts.recordSignIn(sourceType: sourceType, session: session)
        if account.id == musicService.activeAccount?.id {
            // Signed in again to the active account: refresh its session
            // without resetting anything.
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

    /// Makes a signed-in account active.
    func switchTo(_ accountID: UUID) async {
        guard accountID != musicService.activeAccount?.id,
              let account = accounts.account(id: accountID),
              let session = accounts.session(for: accountID),
              musicService.canRestore(session, sourceType: account.sourceType) else { return }
        await activate(account, session: session)
    }

    /// Forgets the account's credentials. Its offline content stays for the
    /// next sign-in.
    func signOut(_ accountID: UUID) async {
        if accountID == musicService.activeAccount?.id {
            await activate(nil, session: nil)
        }
        accounts.signOut(accountID)
    }

    /// Deletes the account: credentials, library state and offline content.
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
                // Nothing stored.
                return nil
            } catch {
                return error.localizedDescription
            }
        }.value
        if let failure {
            Log.app.error("Deleting an account's storage failed: \(failure, privacy: .public)")
        }
    }

    /// Runs a session-boundary action requested by the UI.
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

    /// Deletes the account's downloaded songs and artwork, keeping the account,
    /// its sign-in and its library metadata.
    func clearOfflineContent(_ accountID: UUID) {
        if accountID == musicService.activeAccount?.id {
            library.removeAllDownloads()
            library.clearCache()
            // With nothing pinned any more, this removes all artwork.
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

    /// Bytes stored for the account (audio, artwork, metadata, index).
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

    // MARK: - Switching

    /// Resets everything dynamic, points storage at `account`'s folder, loads
    /// its library and makes it active (or leaves no account active).
    ///
    /// Storage scanning and index decoding run off the main actor; the
    /// observable reset and root change commit together once they're ready.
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
        // 1. Playback and in-flight work of the previous account.
        player.resetForAccountChange()
        downloader.cancelAll()

        // 2. Prepare the new account's storage off the main actor.
        let root = account.map { storageRoot(for: $0.id) } ?? Self.signedOutRoot(storageRoot: storageRoot)
        async let preparedMedia = MediaStore.prepareRoot(root)
        let preparedIndex = await libraryIndex.prepareStorageDirectory(account == nil ? nil : root)
        let media = await preparedMedia
        guard generation == activationGeneration else { return }

        // 3. Storage, settings and caches of the new account.
        settings.setActiveAccount(account?.id)
        mediaStore.applyPreparedRoot(media)
        libraryIndex.applyPreparedStorage(preparedIndex)
        artworkLoader.reset()
        library.reloadForActiveAccount()

        // 4. The session; observers (CarPlay, the library) rebuild from here.
        if let account, let session {
            accounts.markUsed(account.id)
            musicService.activate(account, session: session)
            if settings.lastSyncDate == nil {
                // First time on this device: fetch the library.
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
    /// Moves a library stored by versions before accounts existed
    /// (`Storage/albums`, `Storage/songs`, the index files) into an account's
    /// folder. Used once, when the existing sign-in becomes the first account.
    /// Anything that can't be moved stays where it was; the account resyncs.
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
