import Observation

@MainActor
@Observable
final class RecentlyPlayedList {
    static let limit = 100

    private(set) var albumIDs: [String]

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let settings: AppSettings

    init(settings: AppSettings) {
        self.settings = settings
        albumIDs = settings.recentlyPlayedAlbumIDs
    }

    func reload() {
        albumIDs = settings.recentlyPlayedAlbumIDs
    }

    func add(_ albumID: String) {
        var updated = albumIDs.filter { $0 != albumID }
        updated.insert(albumID, at: 0)
        if updated.count > Self.limit {
            updated = Array(updated.prefix(Self.limit))
        }
        guard updated != albumIDs else { return }
        set(updated)
    }

    func remove(_ albumID: String) {
        set(albumIDs.filter { $0 != albumID })
    }

    func reorder(_ albumIDs: [String]) {
        set(albumIDs)
    }

    func clear() {
        set([])
    }

    private func set(_ albumIDs: [String]) {
        self.albumIDs = albumIDs
        settings.recentlyPlayedAlbumIDs = albumIDs
        onChange?()
    }
}
