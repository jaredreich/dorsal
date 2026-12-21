import Foundation
import Testing
@testable import MusicClient

private let current = (1...3).map { (number: Int) in TestData.song("c\(number)", album: "current", track: number) }
private let chosen = (1...3).map { (number: Int) in TestData.song("n\(number)", album: "chosen", track: number) }

/// Choosing a song that must download while another plays: the current song
/// keeps playing, unchanged on every surface, until the new file is ready.
@MainActor
struct PendingSelectionTests {
    /// A rig playing `c1` (cached).
    private func playingRig() -> Rig {
        let rig = Rig()
        rig.media.cache("c1")
        rig.coordinator.play(queue: current, startIndex: 0)
        #expect(rig.coordinator.isPlaying)
        return rig
    }

    @Test func currentSongKeepsPlayingUntilTheDownloadFinishes() async {
        let rig = playingRig()
        let stopsBefore = rig.engine.stopCount
        let updatesBefore = rig.nowPlaying.updates.count

        rig.coordinator.play(queue: chosen, startIndex: 1)
        await settle()
        #expect(rig.media.pendingSongIDs.contains("n2"))
        #expect(rig.engine.isRendering, "the current song keeps playing")
        #expect(rig.engine.stopCount == stopsBefore)
        #expect(rig.coordinator.currentSong?.id == "c1")
        #expect(rig.coordinator.isPlaying)
        #expect(!rig.coordinator.isLoading)
        #expect(rig.coordinator.snapshot.pendingSong?.id == "n2")

        rig.media.completeDownload("n2")
        #expect(await waitUntil { rig.coordinator.currentSong?.id == "n2" && rig.coordinator.isPlaying })
        #expect(rig.engine.playedSongIDs == ["c1", "n2"])
        #expect(rig.coordinator.snapshot.pendingSong == nil)
        #expect(rig.coordinator.snapshot.queue.map(\.id) == chosen.map(\.id))

        // Now Playing went straight from the old song playing to the new song
        // playing: no blank, paused or loading state in between.
        let published = rig.nowPlaying.updates.dropFirst(updatesBefore)
        #expect(published.allSatisfy { ($0.song?.id == "c1" || $0.song?.id == "n2") && $0.isPlaying })
    }

    @Test func nextToUncachedSongKeepsCurrentPlayingUntilReady() async {
        let rig = playingRig()
        let stopsBefore = rig.engine.stopCount
        let updatesBefore = rig.nowPlaying.updates.count

        rig.coordinator.playNext()
        await settle()
        #expect(rig.media.pendingSongIDs.contains("c2"))
        #expect(rig.engine.isRendering, "the current song keeps playing")
        #expect(rig.engine.stopCount == stopsBefore)
        #expect(rig.coordinator.currentSong?.id == "c1")
        #expect(rig.coordinator.isPlaying)
        #expect(!rig.coordinator.isLoading)
        #expect(rig.coordinator.snapshot.pendingSong?.id == "c2")

        rig.media.completeDownload("c2")
        #expect(await waitUntil { rig.coordinator.currentSong?.id == "c2" && rig.coordinator.isPlaying })
        #expect(rig.engine.playedSongIDs == ["c1", "c2"])
        #expect(rig.coordinator.snapshot.pendingSong == nil)

        let published = rig.nowPlaying.updates.dropFirst(updatesBefore)
        #expect(published.allSatisfy { ($0.song?.id == "c1" || $0.song?.id == "c2") && $0.isPlaying })
    }

    @Test func previousToUncachedSongKeepsCurrentPlayingUntilReady() async {
        let rig = Rig()
        rig.media.cache("c2")
        rig.coordinator.play(queue: current, startIndex: 1)
        rig.engine.currentTime = 1
        rig.coordinator.playPrevious()
        await settle()
        #expect(rig.media.pendingSongIDs.contains("c1"))
        #expect(rig.engine.isRendering)
        #expect(rig.coordinator.currentSong?.id == "c2")
        #expect(rig.coordinator.snapshot.pendingSong?.id == "c1")

        rig.media.completeDownload("c1")
        #expect(await waitUntil { rig.coordinator.currentSong?.id == "c1" && rig.coordinator.isPlaying })
        #expect(rig.engine.playedSongIDs == ["c2", "c1"])
    }

    @Test func pausingWhileItDownloadsLoadsTheSelectionPaused() async {
        let rig = playingRig()
        rig.coordinator.play(queue: chosen, startIndex: 0)
        await settle()
        rig.coordinator.pause()
        #expect(!rig.engine.isRendering)
        #expect(rig.coordinator.currentSong?.id == "c1")

        rig.media.completeDownload("n1")
        #expect(await waitUntil { rig.coordinator.currentSong?.id == "n1" })
        await settle()
        #expect(!rig.coordinator.isPlaying)
        #expect(rig.engine.playedSongIDs == ["c1"], "nothing starts while paused")
        rig.coordinator.resume()
        #expect(rig.engine.playedSongIDs == ["c1", "n1"])
        #expect(rig.coordinator.isPlaying)
    }

    @Test func aFailedDownloadMakesTheSelectionCurrentAndFailed() async {
        let rig = playingRig()
        rig.coordinator.play(queue: chosen, startIndex: 0)
        await settle()
        rig.media.failDownload("n1")
        #expect(await waitUntil { rig.coordinator.currentSong?.id == "n1" })
        #expect(rig.coordinator.snapshot.preparationFailed)
        #expect(!rig.engine.isRendering)
        #expect(rig.coordinator.snapshot.pendingSong == nil)
    }

    @Test func aNewerSelectionReplacesThePendingOne() async {
        let rig = playingRig()
        rig.coordinator.play(queue: chosen, startIndex: 0)
        await settle()
        rig.media.cache("n3")
        rig.coordinator.play(queue: chosen, startIndex: 2)
        #expect(rig.coordinator.currentSong?.id == "n3")
        #expect(rig.coordinator.snapshot.pendingSong == nil)

        rig.media.completeDownload("n1")
        await settle()
        #expect(rig.coordinator.currentSong?.id == "n3", "the replaced download doesn't switch songs")
        #expect(rig.engine.playedSongIDs == ["c1", "n3"])
    }

    @Test func nextOrStopCancelsThePendingSelection() async {
        let rig = playingRig()
        rig.media.cache("c2")
        rig.coordinator.play(queue: chosen, startIndex: 0)
        await settle()
        rig.coordinator.playNext()
        #expect(rig.coordinator.currentSong?.id == "c2")
        #expect(rig.coordinator.snapshot.pendingSong == nil)
        rig.media.completeDownload("n1")
        await settle()
        #expect(rig.coordinator.currentSong?.id == "c2")

        rig.coordinator.play(queue: chosen, startIndex: 1)
        await settle()
        rig.coordinator.stop()
        rig.media.completeDownload("n2")
        await settle()
        #expect(rig.coordinator.currentSong == nil)
    }

    @Test func endOfTheCurrentSongMovesToTheSelection() async {
        let rig = playingRig()
        rig.coordinator.play(queue: chosen, startIndex: 0)
        await settle()
        rig.engine.isRendering = false
        rig.engine.emit(.endOfAudio)
        #expect(await waitUntil { rig.coordinator.currentSong?.id == "n1" })
        #expect(rig.coordinator.isLoading, "now waiting on the download, shown as loading")
        rig.media.completeDownload("n1")
        #expect(await waitUntil { rig.coordinator.isPlaying && rig.coordinator.currentSong?.id == "n1" })
    }

    @Test func selectingWhilePausedLoadsTheSelectionDirectly() async {
        let rig = playingRig()
        rig.coordinator.pause()
        rig.coordinator.play(queue: chosen, startIndex: 0)
        #expect(rig.coordinator.currentSong?.id == "n1")
        #expect(rig.coordinator.isLoading)
        #expect(rig.coordinator.snapshot.pendingSong == nil)
    }

    @Test func aCachedSelectionPublishesOnce() {
        let rig = playingRig()
        rig.media.cache("n1")
        let before = rig.nowPlaying.updates.count
        rig.coordinator.play(queue: chosen, startIndex: 0)
        #expect(rig.nowPlaying.updates.count == before + 1)
        #expect(rig.nowPlaying.updates.last?.song?.id == "n1")
        #expect(rig.nowPlaying.updates.last?.isPlaying == true)
    }
}
