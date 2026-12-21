import Foundation
import Intents
import Testing
@testable import MusicClient

@MainActor
struct SiriMediaResolverTests {
    private func resolver() throws -> SiriMediaResolver {
        let root = TestEnvironment.temporaryDirectory()
        let store = MediaStore(rootDirectory: root)
        let sunrise = Album(id: "sunrise", name: "Sunrise", artistName: "Aurora Band")
        let nightfall = Album(id: "nightfall", name: "Nightfall", artistName: "Dusk Trio")
        func song(_ id: String, _ name: String, _ album: Album, track: Int) -> Song {
            Song(id: id, name: name, artistName: album.artistName, albumName: album.name, albumID: album.id,
                 duration: 100, trackNumber: track, discNumber: nil, mediaTag: nil)
        }
        try store.saveAlbumMetadata(AlbumMetadata(album: sunrise, songs: [song("s1", "First Light", sunrise, track: 1),
                                                                          song("s2", "Nightfall", sunrise, track: 2)]))
        try store.saveAlbumMetadata(AlbumMetadata(album: nightfall, songs: [song("n1", "Stars", nightfall, track: 1)]))
        let index = LibraryIndex(storageDirectory: root)
        index.replaceAlbums([sunrise, nightfall])
        return SiriMediaResolver(index: index)
    }

    private func search(_ type: INMediaItemType, name: String? = nil, artist: String? = nil, album: String? = nil) -> INMediaSearch {
        INMediaSearch(mediaType: type, sortOrder: .unknown, mediaName: name, artistName: artist, albumName: album,
                      genreNames: nil, moodNames: nil, releaseDate: nil, reference: .unknown, mediaIdentifier: nil)
    }

    private func resolve(_ resolver: SiriMediaResolver, _ search: INMediaSearch) -> (type: INMediaItemType, id: String)? {
        switch resolver.choose(search) {
        case .album(let album): return (.album, album.id)
        case .song(let song): return (.song, song.id)
        case nil: return nil
        }
    }

    @Test func choosesWhatToPlay() throws {
        let siri = try resolver()
        let firstLight = resolve(siri, search(.song, name: "first light"))
        #expect(firstLight?.type == .song && firstLight?.id == "s1")
        #expect(resolve(siri, search(.album, name: "Sunrise"))?.id == "sunrise")
        #expect(resolve(siri, search(.artist, name: "Dusk Trio"))?.id == "nightfall")
        #expect(resolve(siri, search(.album, name: "Stars", album: "Nightfall"))?.id == "n1")
        #expect(resolve(siri, search(.unknown, name: "Nightfall"))?.id == "nightfall")
        #expect(resolve(siri, search(.unknown, name: "Aurora"))?.id == "sunrise")
        #expect(resolve(siri, search(.unknown, name: "First Light"))?.id == "s1")
    }

    @Test func nothingMatchingIsUnsupported() throws {
        let siri = try resolver()
        #expect(siri.choose(search(.song, name: "Nope")) == nil)
        #expect(siri.resolve(search(.song, name: "Nope")).count == 1)
    }

    @Test func anyMusicPicksSomething() throws {
        let siri = try resolver()
        #expect(resolve(siri, search(.music))?.type == .album)
        #expect(resolve(siri, search(.song))?.type == .song)
    }
}
