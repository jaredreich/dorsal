import Foundation
import Observation
import UIKit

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
    @ObservationIgnored private var isReloading = false


    var audioQuality: AudioQuality {
        didSet { setJSON(audioQuality, forKey: Key.audioQuality) }
    }

    var prefetchNextSong: Bool {
        didSet { defaults.set(prefetchNextSong, forKey: Key.prefetchNextSong) }
    }

    var selectedFilter: FilterOption {
        didSet { defaults.set(selectedFilter.rawValue, forKey: Key.selectedFilter) }
    }

    var accentColor: UIColor? {
        didSet {
            if let accentColor {
                do {
                    let data = try NSKeyedArchiver.archivedData(withRootObject: accentColor, requiringSecureCoding: false)
                    defaults.set(data, forKey: Key.accentColor)
                } catch {
                    Log.app.error("Encoding accent color failed: \(error.localizedDescription, privacy: .public)")
                }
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

    var customEqualizerGains: [Float]? {
        didSet { setJSON(customEqualizerGains, forKey: Key.equalizerGains) }
    }


    var accounts: [Account] {
        didSet { setJSON(accounts, forKey: Key.accounts) }
    }

    private(set) var activeAccountID: UUID?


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


    var savedPlayback: SavedPlaybackState? {
        didSet { setScopedJSON(savedPlayback, forKey: Key.savedPlayback) }
    }

    init(defaults: UserDefaults = .standard, groupDefaults: UserDefaults? = SharedStorage.groupDefaults) {
        self.defaults = defaults
        self.groupDefaults = groupDefaults
        // Assign stored values before enabling didSet observers under @Observable.
        isReloading = true
        audioQuality = Self.json(AudioQuality.self, defaults, Key.audioQuality) ?? .kbps128
        prefetchNextSong = defaults.object(forKey: Key.prefetchNextSong) as? Bool ?? true
        selectedFilter = defaults.string(forKey: Key.selectedFilter).flatMap(FilterOption.init(rawValue:)) ?? .library
        if let data = defaults.data(forKey: Key.accentColor) {
            do {
                accentColor = try NSKeyedUnarchiver.unarchivedObject(ofClass: UIColor.self, from: data)
            } catch {
                Log.app.error("Decoding accent color failed: \(error.localizedDescription, privacy: .public)")
                accentColor = nil
            }
        } else {
            accentColor = nil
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

    func lastSyncDate(forAccount accountID: UUID) -> Date? {
        defaults.object(forKey: Self.scopedKey(Key.lastSyncDate, accountID)) as? Date
    }

    func pinnedAlbumIDs(forAccount accountID: UUID) -> Set<String> {
        Self.json(Set<String>.self, defaults, Self.scopedKey(Key.pinnedAlbumIDs, accountID)) ?? []
    }

    func removeAccountScopedValues(_ accountID: UUID) {
        for key in Key.accountScoped {
            defaults.removeObject(forKey: Self.scopedKey(key, accountID))
        }
    }

    nonisolated static func scopedKey(_ key: String, _ accountID: UUID) -> String {
        "account.\(accountID.uuidString).\(key)"
    }


    private func setJSON<T: Encodable>(_ value: T?, forKey key: String) {
        guard let value else {
            defaults.removeObject(forKey: key)
            return
        }
        do {
            let data = try JSONEncoder().encode(value)
            defaults.set(data, forKey: key)
        } catch {
            Log.app.error("Encoding setting \(key, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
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
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            Log.app.error("Decoding setting \(key, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
