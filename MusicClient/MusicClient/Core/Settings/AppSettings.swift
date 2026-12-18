import Foundation
import Observation
import UIKit

/// Typed access to everything the app keeps in `UserDefaults`. Nothing else
/// reads or writes defaults directly.
///
/// Preferences (audio quality, equalizer, theme…) are global. Library and
/// playback state is per account: it's stored under keys prefixed with the
/// active account's UUID and reloaded when the active account changes.
@MainActor
@Observable
final class AppSettings {
    enum Key {
        static let audioQuality = "audioQuality"
        static let prefetchNextSong = "prefetchNextSong"
        static let selectedFilter = "selectedFilter"
        static let accentColor = "accentColor"
        static let isEqualizerEnabled = "isEqualizerEnabled"
        static let equalizerPresetID = "equalizerPresetId"
        static let equalizerGains = "equalizerGains"
        static let accounts = "accounts"
        static let activeAccountID = "activeAccountID"
        // Per account (prefixed with the account UUID).
        static let pinnedAlbumIDs = "pinnedAlbums"
        static let recentlyPlayedAlbumIDs = "recentlyPlayedAlbumIds"
        static let savedPlayback = "playbackState"
        static let isSongsIndexed = "isSongsIndexed"
        static let lastIndexedDate = "lastIndexedDate"
        static let lastSyncDate = "lastSyncDate"

        static let accountScoped = [pinnedAlbumIDs, recentlyPlayedAlbumIDs, savedPlayback, isSongsIndexed, lastIndexedDate, lastSyncDate]
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let groupDefaults: UserDefaults?
    /// Suppresses writes while account-scoped values are being reloaded.
    @ObservationIgnored private var isReloading = false

    // MARK: - User preferences

    var audioQuality: AudioQuality {
        didSet { setJSON(audioQuality, forKey: Key.audioQuality) }
    }

    /// Download the next song in the queue as soon as the current one starts.
    var prefetchNextSong: Bool {
        didSet { defaults.set(prefetchNextSong, forKey: Key.prefetchNextSong) }
    }

    /// The library filter shown on the phone.
    var selectedFilter: FilterOption {
        didSet { defaults.set(selectedFilter.rawValue, forKey: Key.selectedFilter) }
    }

    /// Custom accent color, or nil for the default.
    var accentColor: UIColor? {
        didSet {
            if let accentColor,
               let data = try? NSKeyedArchiver.archivedData(withRootObject: accentColor, requiringSecureCoding: false) {
                defaults.set(data, forKey: Key.accentColor)
            } else {
                defaults.removeObject(forKey: Key.accentColor)
            }
        }
    }

    var isEqualizerEnabled: Bool {
        didSet { defaults.set(isEqualizerEnabled, forKey: Key.isEqualizerEnabled) }
    }

    var equalizerPresetID: String? {
        didSet { defaults.set(equalizerPresetID, forKey: Key.equalizerPresetID) }
    }

    /// Gains of the custom equalizer preset.
    var customEqualizerGains: [Float]? {
        didSet { setJSON(customEqualizerGains, forKey: Key.equalizerGains) }
    }

    // MARK: - Accounts

    /// Every remembered account.
    var accounts: [Account] {
        didSet { setJSON(accounts, forKey: Key.accounts) }
    }

    /// The account the library, downloads and playback belong to.
    private(set) var activeAccountID: UUID?

    // MARK: - Library state (per account)

    var pinnedAlbumIDs: Set<String> {
        didSet { setScopedJSON(pinnedAlbumIDs, forKey: Key.pinnedAlbumIDs) }
    }

    var recentlyPlayedAlbumIDs: [String] {
        didSet { setScopedJSON(recentlyPlayedAlbumIDs, forKey: Key.recentlyPlayedAlbumIDs) }
    }

    var isSongsIndexed: Bool {
        didSet { setScoped(isSongsIndexed, forKey: Key.isSongsIndexed) }
    }

    var lastIndexedDate: Date? {
        didSet { setScoped(lastIndexedDate, forKey: Key.lastIndexedDate) }
    }

    var lastSyncDate: Date? {
        didSet { setScoped(lastSyncDate, forKey: Key.lastSyncDate) }
    }

    // MARK: - Playback (per account)

    var savedPlayback: SavedPlaybackState? {
        didSet { setScopedJSON(savedPlayback, forKey: Key.savedPlayback) }
    }

    init(defaults: UserDefaults = .standard, groupDefaults: UserDefaults? = SharedStorage.groupDefaults) {
        self.defaults = defaults
        self.groupDefaults = groupDefaults
        // With @Observable, assignments in init run the didSet observers. Keep
        // the placeholder values below from overwriting what's stored.
        isReloading = true
        audioQuality = Self.json(AudioQuality.self, defaults, Key.audioQuality) ?? .kbps128
        prefetchNextSong = defaults.object(forKey: Key.prefetchNextSong) as? Bool ?? true
        selectedFilter = defaults.string(forKey: Key.selectedFilter).flatMap(FilterOption.init(rawValue:)) ?? .library
        accentColor = defaults.data(forKey: Key.accentColor).flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClass: UIColor.self, from: $0)
        }
        isEqualizerEnabled = defaults.bool(forKey: Key.isEqualizerEnabled)
        equalizerPresetID = defaults.string(forKey: Key.equalizerPresetID)
        customEqualizerGains = Self.json([Float].self, defaults, Key.equalizerGains)
        accounts = Self.json([Account].self, defaults, Key.accounts) ?? []
        activeAccountID = defaults.string(forKey: Key.activeAccountID).flatMap(UUID.init(uuidString:))

        pinnedAlbumIDs = []
        recentlyPlayedAlbumIDs = []
        isSongsIndexed = false
        lastIndexedDate = nil
        lastSyncDate = nil
        savedPlayback = nil
        isReloading = false
        reloadAccountScopedValues()
    }

    // MARK: - Switching accounts

    /// Makes `accountID` the active account (nil for none) and loads its
    /// library and playback state.
    func setActiveAccount(_ accountID: UUID?) {
        activeAccountID = accountID
        defaults.set(accountID?.uuidString, forKey: Key.activeAccountID)
        groupDefaults?.set(accountID?.uuidString, forKey: SharedStorage.activeAccountKey)
        reloadAccountScopedValues()
    }

    private func reloadAccountScopedValues() {
        isReloading = true
        defer { isReloading = false }
        pinnedAlbumIDs = scopedJSON(Set<String>.self, Key.pinnedAlbumIDs) ?? []
        recentlyPlayedAlbumIDs = scopedJSON([String].self, Key.recentlyPlayedAlbumIDs) ?? []
        isSongsIndexed = scopedObject(Key.isSongsIndexed) as? Bool ?? false
        lastIndexedDate = scopedObject(Key.lastIndexedDate) as? Date
        lastSyncDate = scopedObject(Key.lastSyncDate) as? Date
        savedPlayback = scopedJSON(SavedPlaybackState.self, Key.savedPlayback)
    }

    /// The last sync date of any account (for account details).
    func lastSyncDate(forAccount accountID: UUID) -> Date? {
        defaults.object(forKey: Self.scopedKey(Key.lastSyncDate, accountID)) as? Date
    }

    func pinnedAlbumIDs(forAccount accountID: UUID) -> Set<String> {
        Self.json(Set<String>.self, defaults, Self.scopedKey(Key.pinnedAlbumIDs, accountID)) ?? []
    }

    /// Clears an account's library state (when its offline content is cleared).
    func clearPinnedAlbums(forAccount accountID: UUID) {
        if accountID == activeAccountID {
            pinnedAlbumIDs = []
        } else {
            defaults.removeObject(forKey: Self.scopedKey(Key.pinnedAlbumIDs, accountID))
        }
    }

    /// Deletes everything stored for an account (when it's removed).
    func removeAccountScopedValues(_ accountID: UUID) {
        for key in Key.accountScoped {
            defaults.removeObject(forKey: Self.scopedKey(key, accountID))
        }
    }

    /// Moves library state saved by earlier versions (before accounts) into
    /// `accountID`. Used once, when the existing sign-in becomes the first
    /// account.
    func adoptLegacyLibraryState(into accountID: UUID) {
        for key in Key.accountScoped {
            guard let value = defaults.object(forKey: key) else { continue }
            defaults.set(value, forKey: Self.scopedKey(key, accountID))
            defaults.removeObject(forKey: key)
        }
        if accountID == activeAccountID {
            reloadAccountScopedValues()
        }
    }

    nonisolated static func scopedKey(_ key: String, _ accountID: UUID) -> String {
        "account.\(accountID.uuidString).\(key)"
    }

    // MARK: - Encoding

    private func setJSON<T: Encodable>(_ value: T?, forKey key: String) {
        guard let value else {
            defaults.removeObject(forKey: key)
            return
        }
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }

    private func setScopedJSON<T: Encodable>(_ value: T?, forKey key: String) {
        guard !isReloading, let accountID = activeAccountID else { return }
        setJSON(value, forKey: Self.scopedKey(key, accountID))
    }

    private func setScoped(_ value: Any?, forKey key: String) {
        guard !isReloading, let accountID = activeAccountID else { return }
        defaults.set(value, forKey: Self.scopedKey(key, accountID))
    }

    private func scopedObject(_ key: String) -> Any? {
        guard let accountID = activeAccountID else { return nil }
        return defaults.object(forKey: Self.scopedKey(key, accountID))
    }

    private func scopedJSON<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        guard let accountID = activeAccountID else { return nil }
        return Self.json(type, defaults, Self.scopedKey(key, accountID))
    }

    private static func json<T: Decodable>(_ type: T.Type, _ defaults: UserDefaults, _ key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
