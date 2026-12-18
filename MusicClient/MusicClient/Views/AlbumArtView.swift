import SwiftUI

struct AlbumArtView: View {
    let albumID: String
    let size: CGFloat

    @Environment(ArtworkLoader.self) private var artworkLoader
    @State private var loadedImage: UIImage?

    var body: some View {
        // Prefer what the last load produced; on first appearance, use the memory
        // cache synchronously so known artwork never flashes a placeholder.
        let image = loadedImage ?? artworkLoader.cachedImage(for: albumID)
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
        // Reloads when the album changes or its artwork is invalidated by a sync.
        .task(id: "\(albumID)#\(artworkLoader.generation(for: albumID))") {
            guard !albumID.isEmpty else {
                loadedImage = nil
                return
            }
            loadedImage = await artworkLoader.image(for: albumID)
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
