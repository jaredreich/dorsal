import Intents

@MainActor
final class SiriVocabulary {
    private var lastDonatedArtists: [String]?

    func donateArtists(of albums: [Album]) {
        var seen = Set<String>()
        let artists = albums.map(\.artistName).filter { !$0.isEmpty && seen.insert($0).inserted }
        guard artists != lastDonatedArtists else { return }
        lastDonatedArtists = artists

        Task.detached(priority: .utility) {
            INVocabulary.shared().setVocabularyStrings(NSOrderedSet(array: artists), of: .mediaMusicArtistName)
            Log.intents.debug("Donated vocabulary to Siri: \(artists.count) artists")
        }
    }

    func reset() {
        lastDonatedArtists = nil
    }
}
