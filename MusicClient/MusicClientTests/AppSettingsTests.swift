import Foundation
import Testing
import UIKit
@testable import MusicClient

@MainActor
struct AppSettingsTests {
    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "AppSettingsTests-\(UUID().uuidString)")!
    }

    private func makeSettings(_ defaults: UserDefaults) -> AppSettings {
        AppSettings(defaults: defaults, groupDefaults: nil)
    }

    @Test func defaultsWhenNothingStored() {
        let settings = makeSettings(makeDefaults())
        #expect(settings.audioQuality == .kbps128)
        #expect(settings.prefetchNextSong == true)
        #expect(settings.selectedFilter == .library)
        #expect(settings.accentColor == nil)
        #expect(settings.isEqualizerEnabled == false)
        #expect(settings.equalizerPresetID == nil)
        #expect(settings.customEqualizerGains == nil)
        #expect(settings.pinnedAlbumIDs.isEmpty)
        #expect(settings.recentlyPlayedAlbumIDs.isEmpty)
        #expect(settings.isSongsIndexed == false)
        #expect(settings.lastSyncDate == nil)
        #expect(settings.savedPlayback == nil)
    }

    /// Values written the way earlier versions wrote them must still load.
    @Test func readsExistingKeysAndEncodings() throws {
        let defaults = makeDefaults()
        let encoder = JSONEncoder()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        defaults.set(try encoder.encode(AudioQuality.original), forKey: "audioQuality")
        defaults.set(false, forKey: "prefetchNextSong")
        defaults.set("Recently Played", forKey: "selectedFilter")
        defaults.set(true, forKey: "isEqualizerEnabled")
        defaults.set("rock", forKey: "equalizerPresetId")
        defaults.set(try encoder.encode([Float](repeating: 2, count: 10)), forKey: "equalizerGains")
        defaults.set(try encoder.encode(Set(["a1", "a2"])), forKey: "pinnedAlbums")
        defaults.set(try encoder.encode(["a2", "a1"]), forKey: "recentlyPlayedAlbumIds")
        defaults.set(true, forKey: "isSongsIndexed")
        defaults.set(date, forKey: "lastIndexedDate")
        defaults.set(date, forKey: "lastSyncDate")
        defaults.set(Data(#"{"albumId":"al","songId":"s1","currentTime":42.5,"wasPlaying":true}"#.utf8), forKey: "playbackState")
        let color = UIColor(red: 0.1, green: 0.2, blue: 0.3, alpha: 1)
        defaults.set(try NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: false), forKey: "accentColor")

        let settings = makeSettings(defaults)
        // Library state saved before accounts existed is adopted by the first account.
        let accountID = UUID()
        settings.setActiveAccount(accountID)
        #expect(settings.pinnedAlbumIDs.isEmpty)
        settings.adoptLegacyLibraryState(into: accountID)
        #expect(defaults.object(forKey: "pinnedAlbums") == nil)
        #expect(settings.audioQuality == .original)
        #expect(settings.prefetchNextSong == false)
        #expect(settings.selectedFilter == .recentlyPlayed)
        #expect(settings.isEqualizerEnabled)
        #expect(settings.equalizerPresetID == "rock")
        #expect(settings.customEqualizerGains == [Float](repeating: 2, count: 10))
        #expect(settings.pinnedAlbumIDs == ["a1", "a2"])
        #expect(settings.recentlyPlayedAlbumIDs == ["a2", "a1"])
        #expect(settings.isSongsIndexed)
        #expect(settings.lastIndexedDate == date)
        #expect(settings.lastSyncDate == date)
        #expect(settings.savedPlayback == SavedPlaybackState(albumID: "al", songID: "s1", currentTime: 42.5, wasPlaying: true))
        #expect(settings.accentColor == color)
    }

    @Test func writesRoundTrip() {
        let defaults = makeDefaults()
        let settings = makeSettings(defaults)
        let accountID = UUID()
        settings.setActiveAccount(accountID)
        settings.audioQuality = .kbps256
        settings.selectedFilter = .offline
        settings.savedPlayback = SavedPlaybackState(albumID: "a", songID: "s", currentTime: 1, wasPlaying: nil)
        settings.lastIndexedDate = Date(timeIntervalSince1970: 5)
        settings.lastIndexedDate = nil

        let reloaded = makeSettings(defaults)
        #expect(reloaded.activeAccountID == accountID)
        #expect(reloaded.audioQuality == .kbps256)
        #expect(reloaded.selectedFilter == .offline)
        #expect(reloaded.savedPlayback?.songID == "s")
        #expect(reloaded.lastIndexedDate == nil)
        #expect(defaults.string(forKey: "selectedFilter") == "Offline")

        settings.savedPlayback = nil
        #expect(defaults.object(forKey: AppSettings.scopedKey("playbackState", accountID)) == nil)
    }

    @Test func libraryStateIsPerAccount() {
        let defaults = makeDefaults()
        let settings = makeSettings(defaults)
        let first = UUID()
        let second = UUID()
        settings.setActiveAccount(first)
        settings.pinnedAlbumIDs = ["a"]
        settings.recentlyPlayedAlbumIDs = ["a", "b"]
        settings.lastSyncDate = Date(timeIntervalSince1970: 10)

        settings.setActiveAccount(second)
        #expect(settings.pinnedAlbumIDs.isEmpty)
        #expect(settings.recentlyPlayedAlbumIDs.isEmpty)
        #expect(settings.lastSyncDate == nil)
        #expect(settings.lastSyncDate(forAccount: first) == Date(timeIntervalSince1970: 10))
        #expect(settings.pinnedAlbumIDs(forAccount: first) == ["a"])

        settings.setActiveAccount(first)
        #expect(settings.pinnedAlbumIDs == ["a"])
        settings.removeAccountScopedValues(first)
        settings.setActiveAccount(first)
        #expect(settings.pinnedAlbumIDs.isEmpty)
    }

    @Test func noActiveAccountWritesNothing() {
        let defaults = makeDefaults()
        let settings = makeSettings(defaults)
        settings.pinnedAlbumIDs = ["x"]
        #expect(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("account.") })
        #expect(defaults.object(forKey: "pinnedAlbums") == nil)
    }
}
