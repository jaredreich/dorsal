import Foundation

/// The play queue: an ordered list of songs and the current position in it.
struct PlaybackQueue: Equatable, Sendable {
    private(set) var songs: [Song] = []
    private(set) var index = 0

    init(songs: [Song] = [], index: Int = 0) {
        set(songs, startIndex: index)
    }

    var currentSong: Song? { songs.indices.contains(index) ? songs[index] : nil }
    var hasNext: Bool { !songs.isEmpty && index < songs.count - 1 }
    var hasPrevious: Bool { !songs.isEmpty && index > 0 }
    var isEmpty: Bool { songs.isEmpty }

    func peekNext() -> Song? {
        hasNext ? songs[index + 1] : nil
    }

    mutating func set(_ songs: [Song], startIndex: Int) {
        self.songs = songs
        index = songs.isEmpty ? 0 : min(max(startIndex, 0), songs.count - 1)
    }

    @discardableResult
    mutating func next() -> Song? {
        guard hasNext else { return nil }
        index += 1
        return currentSong
    }

    @discardableResult
    mutating func previous() -> Song? {
        guard hasPrevious else { return nil }
        index -= 1
        return currentSong
    }

    @discardableResult
    mutating func jump(to newIndex: Int) -> Song? {
        guard songs.indices.contains(newIndex) else { return nil }
        index = newIndex
        return currentSong
    }

    /// Replaces the songs around the current song. Ignored when the current
    /// song isn't in the new list, so the current song never changes silently.
    mutating func replace(with newSongs: [Song]) {
        guard let current = currentSong,
              let newIndex = newSongs.firstIndex(where: { $0.id == current.id }) else { return }
        songs = newSongs
        index = newIndex
    }

    mutating func clear() {
        songs = []
        index = 0
    }
}
