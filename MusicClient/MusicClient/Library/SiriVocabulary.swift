import Intents

/// Gives Siri the library's artist names so voice requests recognize them.
@MainActor
final class SiriVocabulary {
    private var lastDonatedArtists: [String]?

    /// Donates the albums' distinct artist names, unless they're unchanged
    /// since the last donation. The work happens off the main thread.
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

    /// Forgets what was donated (another account is active).
    func reset() {
        lastDonatedArtists = nil
    }
}
