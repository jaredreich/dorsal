import SwiftUI

struct AlbumArtView: View {
    private struct LoadedArtwork {
        let key: String
        let image: UIImage
    }

    let albumID: String
    let size: CGFloat

    @Environment(ArtworkLoader.self) private var artworkLoader
    @State private var loadedArtwork: LoadedArtwork?

    var body: some View {
        let taskKey = "\(albumID)#\(artworkLoader.generation(for: albumID))"
        // Prefer the matching loaded image and use cached or stored artwork synchronously to avoid flashes.
        let image = loadedArtwork?.key == taskKey ? loadedArtwork?.image : artworkLoader.cachedOrStoredImage(for: albumID)
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                placeholderView
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: 8))
        .task(id: taskKey) {
            guard !albumID.isEmpty else {
                loadedArtwork = nil
                return
            }
            let image = await artworkLoader.image(for: albumID)
            guard !Task.isCancelled else { return }
            loadedArtwork = image.map { LoadedArtwork(key: taskKey, image: $0) }
        }
    }

    private var placeholderView: some View {
        Rectangle()
            .foregroundStyle(.gray.opacity(0.3))
            .overlay {
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.3))
                    .foregroundStyle(.gray)
            }
    }
}
