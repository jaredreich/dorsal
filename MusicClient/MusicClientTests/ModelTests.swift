import Foundation
import Testing
@testable import MusicClient

struct ModelTests {
    private func song(_ id: String, disc: Int?, track: Int?) -> Song {
        Song(id: id, name: id, artistName: "A", albumName: "Al", albumID: "al",
             duration: 60, trackNumber: track, discNumber: disc, mediaTag: nil)
    }

    @Test func sortsByDiscThenTrack() {
        let songs = [song("d2t1", disc: 2, track: 1), song("d1t2", disc: 1, track: 2),
                     song("d1t1", disc: 1, track: 1), song("nodisc3", disc: nil, track: 3)]
        #expect(songs.sortedByTrack().map(\.id) == ["d1t1", "d1t2", "nodisc3", "d2t1"])
    }

    @Test func albumStandardSortByArtistThenYear() {
        let a = Album(id: "1", name: "X", artistName: "beta", year: 2001)
        let b = Album(id: "2", name: "Y", artistName: "Alpha", year: 1999)
        let c = Album(id: "3", name: "Z", artistName: "Alpha", year: nil)
        let d = Album(id: "4", name: "W", artistName: "Alpha", year: 1990)
        let sorted = [a, b, c, d].sorted(by: Album.standardSort)
        #expect(sorted.map(\.id) == ["4", "2", "3", "1"])
    }

    @Test func formattedDuration() {
        #expect(TimeInterval(0).formattedDuration == "0:00")
        #expect(TimeInterval(65).formattedDuration == "1:05")
        #expect(TimeInterval(3601).formattedDuration == "1:00:01")
    }
}

/// Renamed properties keep their stored JSON names, so libraries, indexes and
/// saved playback written by earlier versions still load.
struct StoredKeyTests {
    private func keys<T: Encodable>(_ value: T) throws -> Set<String> {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any]
        return Set(object?.keys.map { $0 } ?? [])
    }

    @Test func storedKeysAreUnchanged() throws {
        let song = Song(id: "s", name: "n", artistName: "a", albumName: "al", albumID: "a1", duration: 1,
                        trackNumber: 1, discNumber: 1, mediaTag: "t")
        #expect(try keys(song) == ["id", "name", "artistName", "albumName", "albumId", "duration", "trackNumber", "discNumber", "mediaTag"])
        let entry = SongSearchEntry(id: "s", name: "n", artistName: "a", albumName: "al", albumID: "a1", duration: 1)
        #expect(try keys(entry) == ["id", "name", "artistName", "albumName", "albumId", "duration"])
        let saved = SavedPlaybackState(albumID: "a1", songID: "s", currentTime: 3, wasPlaying: true)
        #expect(try keys(saved) == ["albumId", "songId", "currentTime", "wasPlaying"])

        let decoded = try JSONDecoder().decode(SongSearchEntry.self, from: Data(#"{"id":"s","name":"n","artistName":"a","albumName":"al","albumId":"a9","duration":null}"#.utf8))
        #expect(decoded.albumID == "a9")
    }
}

struct LibraryFormatTests {
    @Test func unknownArtistIsADisplayFallback() {
        #expect(LibraryFormat.artist("Band") == "Band")
        #expect(LibraryFormat.artist("") == String(localized: "general.unknown_artist"))
        // Libraries synced by earlier versions stored the English text.
        #expect(LibraryFormat.artist("Unknown Artist") == String(localized: "general.unknown_artist"))
    }

    @Test func phrasesUseOneEntryWithPluralForms() {
        #expect(LibraryFormat.trackCount(1) == "1 track")
        #expect(LibraryFormat.trackCount(12) == "12 tracks")
        #expect(LibraryFormat.minuteCount(1) == "1 minute")
        #expect(LibraryFormat.disc(2) == "Disc 2")
        let songs = [TestData.song("a", duration: 90), TestData.song("b", duration: 90)]
        #expect(LibraryFormat.albumSummary(year: 1999, songs: songs) == "1999 · 2 tracks · 3 minutes")
        #expect(LibraryFormat.bitrate(bytes: 4_000_000, duration: 100) == "320 kbps")
        #expect(LibraryFormat.bitrate(bytes: 1, duration: 0) == nil)
        #expect(LibraryFormat.bytes(1_500_000).contains("MB"))
    }
}

struct UnknownArtistSortTests {
    @Test func unknownArtistsSortLast() {
        let albums = [
            Album(id: "u1", name: "Untitled", artistName: ""),
            Album(id: "z", name: "Zed", artistName: "Zebra", year: 2001),
            Album(id: "u2", name: "Old Rip", artistName: "Unknown Artist"),
            Album(id: "a", name: "First", artistName: "Aardvark"),
        ]
        let sorted = albums.sorted(by: Album.standardSort).map(\.id)
        #expect(Array(sorted.prefix(2)) == ["a", "z"])
        #expect(Set(sorted.suffix(2)) == ["u1", "u2"])
    }

    @Test func unknownArtistsGoInTheLastCarPlayGroup() {
        let albums = [Album(id: "u", name: "U", artistName: ""), Album(id: "b", name: "B", artistName: "Band")]
        #expect(CarPlayModelBuilder.groupedByInitial(albums).map(\.letter) == ["B", "#"])
    }
}
