import CarPlay
import Foundation
import Testing
@testable import MusicClient

private let roomyLimits = CarPlayLimits(maximumItemCount: 500, maximumSectionCount: 50)

private func strings() -> CarPlayModelBuilder.Strings {
    var strings = CarPlayModelBuilder.Strings()
    strings.title = { $0.rawValue }
    strings.randomAlbum = "Random"
    strings.play = "Play"
    strings.albumSummary = { year, songs in
        ((year.map { [String($0)] } ?? []) + ["\(songs.count) tracks", "\(songs.totalMinutes) min"]).joined(separator: " · ")
    }
    strings.disc = { "Disc \($0)" }
    return strings
}

private extension CarPlayListModel {
    var testRowCount: Int {
        sections.reduce(0) { $0 + $1.rows.count }
    }
}

struct CarPlayBuilderTests {
    private let albums = [
        TestData.album("a1", artist: "Alpha"),
        TestData.album("a2", artist: "beta"),
        TestData.album("a3", artist: "42 Collective"),
        TestData.album("a4", artist: "Bravo"),
    ]

    @Test func libraryGroupsByInitialWithRandomRowFirst() {
        let model = CarPlayModelBuilder.tab(.library, albums: albums, playing: CarPlayPlaying(), limits: roomyLimits, strings: strings())
        #expect(model.sections.first?.rows.map(\.kind) == [.randomAlbum])
        #expect(model.sections.dropFirst().map(\.header) == ["A", "B", "#"])
        #expect(model.sections[2].rows.map(\.id) == ["album:a2", "album:a4"])
        #expect(model.sections.last?.rows.map(\.id) == ["album:a3"])
        #expect(model.sections.dropFirst().allSatisfy { $0.indexTitle == $0.header })
    }

    @Test func offlineHasNoRandomRowAndEmptyLibraryHasNone() {
        let offline = CarPlayModelBuilder.tab(.offline, albums: albums, playing: CarPlayPlaying(), limits: roomyLimits, strings: strings())
        #expect(!offline.sections.flatMap(\.rows).contains { $0.kind == .randomAlbum })
        let empty = CarPlayModelBuilder.tab(.library, albums: [], playing: CarPlayPlaying(), limits: roomyLimits, strings: strings())
        #expect(empty.testRowCount == 0)
    }

    @Test func playingIndicatorOnlyOnTheCurrentAlbumWhilePlaying() {
        let playing = CarPlayPlaying(songID: "s1", albumID: "a2")
        let model = CarPlayModelBuilder.tab(.recentlyPlayed, albums: albums, playing: playing, limits: roomyLimits, strings: strings())
        let rows = model.sections.flatMap(\.rows)
        #expect(rows.filter(\.isPlaying).map(\.id) == ["album:a2"])
        #expect(rows.allSatisfy { $0.indicator == .leading })

        var paused = PlaybackSnapshot()
        paused.currentSong = TestData.song("s1", album: "a2")
        paused.isPlaying = false
        #expect(CarPlayPlaying(paused) == CarPlayPlaying())
    }

    @Test func largeLibrarySwitchesToAnIndex() {
        let many = (0..<10_000).map { TestData.album("a\($0)", artist: "\(Character(UnicodeScalar(65 + $0 % 26)!))rtist") }
        let limits = CarPlayLimits(maximumItemCount: 500, maximumSectionCount: 50)
        let model = CarPlayModelBuilder.tab(.library, albums: many, playing: CarPlayPlaying(), limits: limits, strings: strings())
        #expect(model.testRowCount <= limits.maximumItemCount)
        #expect(model.sections.count <= limits.maximumSectionCount)
        let letters = model.sections.last!.rows
        #expect(letters.count == 26)
        #expect(letters.first?.kind == .letter("A", filter: .library))
        #expect(letters.first?.accessory == .disclosure)

        let aList = CarPlayModelBuilder.letterList("A", albums: many, playing: CarPlayPlaying(), limits: limits)
        #expect(aList.testRowCount == 385)
        #expect(aList.sections[0].rows.allSatisfy { $0.kind == .album(albumID: String($0.id.dropFirst(6))) })
        let capped = CarPlayModelBuilder.letterList("A", albums: many, playing: CarPlayPlaying(),
                                                    limits: CarPlayLimits(maximumItemCount: 100, maximumSectionCount: 50))
        #expect(capped.testRowCount == 100)
    }

    @Test func latestAddedIsCapped() {
        let many = (0..<800).map { TestData.album("a\($0)") }
        let model = CarPlayModelBuilder.tab(.latestAdded, albums: many, playing: CarPlayPlaying(), limits: roomyLimits, strings: strings())
        #expect(model.testRowCount == 500)
        #expect(model.sections[0].rows.first?.id == "album:a0")
    }

    @Test func albumDetailRowsAccessoriesAndIndicators() {
        let album = Album(id: "al", name: "Record", artistName: "Artist", year: 1999)
        let songs = (1...3).map { (number: Int) in TestData.song("s\(number)", track: number, duration: 120) }
        let model = CarPlayModelBuilder.albumDetail(
            album, songs: songs, playing: CarPlayPlaying(songID: "s2", albumID: "al"),
            isCached: { $0 == "s1" }, pendingSongID: "s3", limits: roomyLimits, strings: strings()
        )
        #expect(model.title == "Record")
        let rows = model.sections[0].rows
        #expect(rows.count == 4)
        #expect(rows[0].kind == .playAlbum(albumID: "al"))
        #expect(rows[0].title == "▶ Play")
        #expect(rows[0].detail == "1999 · 3 tracks · 6 min")
        #expect(rows[0].isPlaying && rows[0].indicator == .leading)
        #expect(rows[1].title == "1. Song s1")
        #expect(rows[1].accessory == .none)
        #expect(rows[2].accessory == .cloud)
        #expect(rows[2].isPlaying && rows[2].indicator == .trailing)
        #expect(rows[3].accessory == .none)
        #expect(!rows[1].isPlaying)
    }

    @Test func multiDiscAlbumsGetOneSectionPerDisc() {
        let album = TestData.album("al")
        let songs = [TestData.song("d1t1", track: 1, disc: 1), TestData.song("d1t2", track: 2, disc: 1),
                     TestData.song("d2t1", track: 1, disc: 2)]
        let model = CarPlayModelBuilder.albumDetail(album, songs: songs, playing: CarPlayPlaying(), isCached: { _ in true },
                                                    pendingSongID: nil, limits: roomyLimits, strings: strings())
        #expect(model.sections.map(\.header) == [nil, "Disc 1", "Disc 2"])
        #expect(model.sections[0].rows.map(\.kind) == [.playAlbum(albumID: "al")])
        #expect(model.sections[2].rows.first?.title == "1. Song d2t1")
    }

    @Test func signedOutIsASingleMessage() {
        let model = CarPlayModelBuilder.signedOut()
        #expect(model.testRowCount == 1)
        #expect(model.sections[0].rows[0].kind == .message)
    }

    @Test func inPlaceDifferences() {
        let row = CarPlayRow(id: "x", kind: .song(songID: "s", albumID: "a"), title: "t", accessory: .cloud, indicator: .trailing)
        var accessoryOnly = row
        accessoryOnly.accessory = .none
        #expect(accessoryOnly.differsOnlyInPlace(from: row))
        var playing = row
        playing.isPlaying = true
        #expect(!playing.differsOnlyInPlace(from: row))
        var renamed = row
        renamed.title = "u"
        #expect(!renamed.differsOnlyInPlace(from: row))
    }
}

struct CarPlayRequestOutcomeTests {
    private func snapshot(selection: Int, playing: Bool = false, loading: Bool = false, prepared: Bool = false,
                          failed: Bool = false, pending: Bool = false) -> PlaybackSnapshot {
        var snapshot = PlaybackSnapshot()
        snapshot.selectionID = selection
        snapshot.isPlaying = playing
        snapshot.isLoading = loading
        snapshot.isPrepared = prepared
        snapshot.preparationFailed = failed
        snapshot.pendingSong = pending ? TestData.song("p") : nil
        return snapshot
    }

    @Test func outcomes() {
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: 3, snapshot: snapshot(selection: 3, loading: true)) == .waiting)
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: 3, snapshot: snapshot(selection: 3)) == .waiting)
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: 3, snapshot: snapshot(selection: 3, playing: true, prepared: true)) == .started)
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: 3, snapshot: snapshot(selection: 3, failed: true)) == .ended)
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: 3, snapshot: snapshot(selection: 3, prepared: true)) == .ended)
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: 3, snapshot: snapshot(selection: 3, playing: true, prepared: true, pending: true)) == .waiting)
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: 3, snapshot: snapshot(selection: 4, playing: true, prepared: true)) == .ended)
    }

    @Test func endToEndWithTheReducer() {
        var state = PlaybackState()
        let songs = [TestData.song("s1")]
        let context = PlaybackContext()
        _ = PlaybackReducer.reduce(&state, .playQueue(songs, startIndex: 0, intent: .play), context)
        let selection = state.selectionID
        let attempt = state.attempt
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: selection, snapshot: PlaybackSnapshot(state)) == .waiting)
        _ = PlaybackReducer.reduce(&state, .fileReady(attempt: attempt, URL(fileURLWithPath: "/tmp/x")), context)
        var started = context
        started.engine = .init(currentTime: 0, duration: 10, isRendering: true, isLoaded: true)
        _ = PlaybackReducer.reduce(&state, .engineStarted(attempt: attempt), started)
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: selection, snapshot: PlaybackSnapshot(state)) == .started)
    }

    @Test func pendingSelectionWaitsUntilTheNewSongPlays() {
        var state = PlaybackState()
        var playing = PlaybackContext()
        playing.engine = .init(currentTime: 5, duration: 100, isRendering: true, isLoaded: true)
        playing.isCached = { $0 == "a1" }
        _ = PlaybackReducer.reduce(&state, .playQueue([TestData.song("a1")], startIndex: 0, intent: .play), playing)
        _ = PlaybackReducer.reduce(&state, .fileReady(attempt: state.attempt, URL(fileURLWithPath: "/tmp/a1")), playing)
        _ = PlaybackReducer.reduce(&state, .engineStarted(attempt: state.attempt), playing)
        #expect(state.phase == .playing)

        _ = PlaybackReducer.reduce(&state, .playQueue([TestData.song("b1")], startIndex: 0, intent: .play), playing)
        let selection = state.selectionID
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: selection, snapshot: PlaybackSnapshot(state)) == .waiting)

        let pendingAttempt = state.pendingSelection!.attempt
        var cached = playing
        cached.isCached = { _ in true }
        _ = PlaybackReducer.reduce(&state, .fileReady(attempt: pendingAttempt, URL(fileURLWithPath: "/tmp/b1")), cached)
        #expect(state.selectionID == selection, "applying the selection keeps its ID")
        _ = PlaybackReducer.reduce(&state, .fileReady(attempt: state.attempt, URL(fileURLWithPath: "/tmp/b1")), cached)
        _ = PlaybackReducer.reduce(&state, .engineStarted(attempt: state.attempt), cached)
        #expect(state.currentSong?.id == "b1")
        #expect(CarPlayRequestOutcome.evaluate(requestSelection: selection, snapshot: PlaybackSnapshot(state)) == .started)
    }
}

@MainActor
struct CarPlayRendererTests {
    private func makeRenderer() -> CarPlayRenderer {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let service = TestEnvironment.signedOutService()
        return CarPlayRenderer(artworkLoader: ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession()))
    }

    private func model(playingID: String? = nil, cloudFor: Set<String> = []) -> CarPlayListModel {
        let rows = (1...3).map { (number: Int) -> CarPlayRow in
            let id = "s\(number)"
            return CarPlayRow(id: id, kind: .song(songID: id, albumID: "a"), title: "Song \(number)",
                              accessory: cloudFor.contains(id) ? .cloud : .none, indicator: .trailing, isPlaying: id == playingID)
        }
        return CarPlayListModel(title: "Album", sections: [CarPlaySection(rows: rows)])
    }

    private func items(_ template: CPListTemplate) -> [CPListItem] {
        template.sections.flatMap(\.items).compactMap { $0 as? CPListItem }
    }

    @Test func storedArtworkShowsOnNewRowsWithoutPlaceholder() throws {
        let store = MediaStore(rootDirectory: TestEnvironment.temporaryDirectory())
        let data = TestEnvironment.pngData()
        try data.write(to: store.artworkURL(albumID: "a1"))
        let service = TestEnvironment.signedOutService()
        let loader = ArtworkLoader(mediaStore: store, musicService: service, urlSession: StubURLProtocol.makeSession())
        let renderer = CarPlayRenderer(artworkLoader: loader)
        let row = CarPlayRow(id: "a1", kind: .album(albumID: "a1"), title: "Album a1", artworkAlbumID: "a1")

        let template = renderer.makeTemplate(CarPlayListModel(title: "Library", sections: [CarPlaySection(rows: [row])])) { _, completion in
            completion()
        }
        let expected = ArtworkLoader.decodeImage(data: data)

        #expect(items(template).first?.image?.cgImage?.width == expected?.cgImage?.width)
        #expect(items(template).first?.image?.cgImage?.height == expected?.cgImage?.height)
    }

    @Test func accessoryChangesApplyInPlace() {
        let renderer = makeRenderer()
        let template = renderer.makeTemplate(model(cloudFor: ["s2"])) { _, completion in completion() }
        let before = items(template)
        #expect(before[1].accessoryType == .cloud)

        #expect(renderer.update(template, to: model()) { _, completion in completion() })
        let after = items(template)
        #expect(after.count == 3)
        for index in 0..<3 {
            #expect(after[index] === before[index])
        }
        #expect(after[1].accessoryType == .none)
    }

    @Test func playingChangesReplaceOnlyTheAffectedRows() {
        let renderer = makeRenderer()
        let template = renderer.makeTemplate(model(playingID: "s1")) { _, completion in completion() }
        let before = items(template)

        renderer.update(template, to: model(playingID: "s2")) { _, completion in completion() }
        let after = items(template)
        #expect(after[0] !== before[0])
        #expect(after[1] !== before[1])
        #expect(after[2] === before[2])
        #expect(after[1].isPlaying)
        #expect(!after[0].isPlaying)
    }

    @Test func playingRowsUsePausePlaybackConfiguration() {
        let renderer = makeRenderer()
        let template = renderer.makeTemplate(model(playingID: "s1")) { _, completion in completion() }
        let rows = items(template)
        #expect(rows[0].isPlaying)
        #expect(!rows[1].isPlaying)
        if #available(iOS 26.4, *) {
            let configuration = rows[0].playbackConfiguration
            #expect(configuration?.preferredPresentation == CPPlaybackConfiguration.Presentation.none)
            #expect(configuration?.playbackAction == .pause)
            #expect(configuration?.elapsedTime == .zero)
            #expect(configuration?.duration == .zero)
            #expect(rows[1].playbackConfiguration == nil)
        }
    }

    @Test func identicalModelChangesNothing() {
        let renderer = makeRenderer()
        let template = renderer.makeTemplate(model()) { _, completion in completion() }
        let before = items(template)
        renderer.update(template, to: model()) { _, completion in completion() }
        #expect(zip(before, items(template)).allSatisfy { $0 === $1 })
    }

    @Test func deferredReplacementKeepsInPlaceChanges() {
        let renderer = makeRenderer()
        let template = renderer.makeTemplate(model(playingID: "s1", cloudFor: ["s3"])) { _, completion in completion() }
        let before = items(template)

        let target = model(playingID: "s2")
        #expect(!renderer.update(template, to: target, allowReplacingSections: false) { _, completion in completion() })
        #expect(items(template)[2] === before[2])
        #expect(items(template)[2].accessoryType == .none)
        #expect(items(template)[1] === before[1])
        #expect(!items(template)[1].isPlaying)

        #expect(renderer.update(template, to: target) { _, completion in completion() })
        #expect(items(template)[1] !== before[1])
        #expect(items(template)[1].isPlaying)
    }

    @Test func messageRowsAreNotSelectable() {
        let renderer = makeRenderer()
        let template = renderer.makeTemplate(CarPlayModelBuilder.signedOut()) { _, completion in completion() }
        #expect(items(template).first?.handler == nil)
    }
}

struct CarPlayAlbumPlayTapTests {
    @Test func tappingThePlayingAlbumShowsNowPlayingWithoutRestarting() {
        var snapshot = PlaybackSnapshot()
        snapshot.currentSong = TestData.song("s1", album: "a1")
        snapshot.isPlaying = true

        #expect(CarPlayAlbumPlayTap.evaluate(albumID: "a1", snapshot: snapshot) == .showNowPlaying)
        #expect(CarPlayAlbumPlayTap.evaluate(albumID: "a2", snapshot: snapshot) == .play)

        snapshot.isPlaying = false
        #expect(CarPlayAlbumPlayTap.evaluate(albumID: "a1", snapshot: snapshot) == .play)

        snapshot.isPlaying = true
        snapshot.currentSong = nil
        #expect(CarPlayAlbumPlayTap.evaluate(albumID: "a1", snapshot: snapshot) == .play)
    }
}

struct CarPlaySongTapTests {
    private func snapshot(current: String?, playing: Bool = false, loading: Bool = false, intent: PlaybackIntent = .pause) -> PlaybackSnapshot {
        var snapshot = PlaybackSnapshot()
        snapshot.currentSong = current.map { TestData.song($0) }
        snapshot.isPlaying = playing
        snapshot.isLoading = loading
        snapshot.intent = intent
        return snapshot
    }

    @Test func tappingTheCurrentSongPlaysItUnlessItsAlreadyPlaying() {
        #expect(CarPlaySongTap.evaluate(songID: "s1", snapshot: snapshot(current: "s1", playing: true, intent: .play)) == .showNowPlaying)
        #expect(CarPlaySongTap.evaluate(songID: "s1", snapshot: snapshot(current: "s1", loading: true, intent: .play)) == .showNowPlaying)
        #expect(CarPlaySongTap.evaluate(songID: "s1", snapshot: snapshot(current: "s1")) == .resumeAndShowNowPlaying)
        #expect(CarPlaySongTap.evaluate(songID: "s1", snapshot: snapshot(current: "s1", loading: true)) == .resumeAndShowNowPlaying)
        #expect(CarPlaySongTap.evaluate(songID: "s2", snapshot: snapshot(current: "s1", playing: true, intent: .play)) == .play)
        #expect(CarPlaySongTap.evaluate(songID: "s1", snapshot: snapshot(current: nil)) == .play)
    }
}
