import Foundation
import ImageIO
import Observation
import UIKit

/// Loads album artwork: memory cache, then the MediaStore file, then the source.
///
/// - Keyed by album ID (all artwork in the app is album artwork).
/// - Concurrent requests for the same album share one load.
/// - Decoding happens off the main thread; network fetches are limited to a few
///   at a time.
/// - Images fetched from the source are persisted, so artwork works offline.
@MainActor
@Observable
final class ArtworkLoader {
    /// Incremented per album when its artwork is invalidated, so views showing
    /// it reload. Read `generation(for:)` in a view's task identity.
    private(set) var generations: [String: Int] = [:]
    /// Incremented when everything is invalidated (account switch).
    private(set) var epoch = 0

    @ObservationIgnored private let mediaStore: MediaStore
    @ObservationIgnored private let musicService: MusicService
    @ObservationIgnored private let urlSession: URLSession
    @ObservationIgnored private let memoryCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private var inFlight: [String: Task<UIImage?, Never>] = [:]
    @ObservationIgnored private let networkLimit = AsyncLimiter(limit: 4)
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?
    /// Looks up an album's artwork revision (set by the composition root to
    /// read from the library).
    @ObservationIgnored var artworkRevision: (String) -> String? = { _ in nil }

    /// Longest edge images are decoded at. Artwork is requested at 500 px.
    nonisolated static let maximumPixelSize = 600

    init(mediaStore: MediaStore, musicService: MusicService, urlSession: URLSession? = nil) {
        self.mediaStore = mediaStore
        self.musicService = musicService
        self.urlSession = urlSession ?? {
            let configuration = URLSessionConfiguration.default
            // Artwork is persisted by the MediaStore; don't keep a second copy.
            configuration.urlCache = nil
            return URLSession(configuration: configuration)
        }()
        memoryCache.totalCostLimit = 150 * 1024 * 1024
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.clearMemory() }
        }
    }

    func generation(for albumID: String) -> Int {
        epoch &* 1_000_003 &+ generations[albumID, default: 0]
    }

    /// Forgets everything in memory (another account's artwork lives in
    /// another folder) and tells views to reload.
    func reset() {
        memoryCache.removeAllObjects()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        generations.removeAll()
        epoch += 1
    }

    /// The image if it's already in memory. Never touches the disk.
    func cachedImage(for albumID: String) -> UIImage? {
        memoryCache.object(forKey: albumID as NSString)
    }

    /// The image from memory or, failing that, decoded synchronously from disk.
    /// For callers that can't wait (CarPlay list rows being built).
    func cachedOrStoredImage(for albumID: String) -> UIImage? {
        if let image = cachedImage(for: albumID) { return image }
        guard let image = Self.decodeImage(at: mediaStore.artworkURL(albumID: albumID)) else { return nil }
        store(image, for: albumID)
        return image
    }

    /// Loads the album's artwork from memory, disk or the source.
    func image(for albumID: String) async -> UIImage? {
        guard !albumID.isEmpty else { return nil }
        if let image = cachedImage(for: albumID) { return image }
        if let task = inFlight[albumID] { return await task.value }

        let generation = generation(for: albumID)
        let fileURL = mediaStore.artworkURL(albumID: albumID)
        let request = musicService.artworkRequest(albumID: albumID, revision: artworkRevision(albumID))
        let urlSession = urlSession
        let networkLimit = networkLimit
        let task = Task<UIImage?, Never> {
            if let image = await Self.decodeImageOffMain(at: fileURL) {
                return image
            }
            guard let request else { return nil }
            return await networkLimit.run {
                await Self.fetchAndPersist(request: request, to: fileURL, session: urlSession)
            }
        }
        inFlight[albumID] = task
        let image = await task.value
        if inFlight[albumID] == task {
            inFlight[albumID] = nil
        }
        // Drop results of loads that started before an invalidation.
        guard generation == self.generation(for: albumID) else { return nil }
        if let image {
            store(image, for: albumID)
        }
        return image
    }

    /// Downloads and persists the album's artwork if it isn't stored yet.
    func prefetch(albumID: String) {
        guard !mediaStore.hasArtwork(albumID: albumID) else { return }
        Task { _ = await image(for: albumID) }
    }

    /// Forgets the album's artwork (memory and disk) so the next load fetches
    /// it again, and tells visible views to reload.
    func invalidate(albumID: String) {
        memoryCache.removeObject(forKey: albumID as NSString)
        inFlight[albumID]?.cancel()
        inFlight[albumID] = nil
        mediaStore.deleteArtwork(albumID: albumID)
        generations[albumID, default: 0] += 1
    }

    func clearMemory() {
        memoryCache.removeAllObjects()
    }

    private func store(_ image: UIImage, for albumID: String) {
        let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        memoryCache.setObject(image, forKey: albumID as NSString, cost: cost)
    }

    // MARK: - Decoding and fetching (off the main actor)

    private nonisolated static func decodeImageOffMain(at url: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) { decodeImage(at: url) }.value
    }

    private nonisolated static func fetchAndPersist(request: URLRequest, to fileURL: URL, session: URLSession) async -> UIImage? {
        do {
            let (data, response) = try await session.data(for: request)
            if let httpResponse = response as? HTTPURLResponse, !(200..<300).contains(httpResponse.statusCode) {
                return nil
            }
            guard let image = decodeImage(data: data) else { return nil }
            // A server's stand-in for missing artwork is marked no-store; show
            // it but don't keep it as the album's artwork.
            let cacheControl = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control")?.lowercased() ?? ""
            if !cacheControl.contains("no-store") {
                do {
                    try data.write(to: fileURL, options: .atomic)
                } catch {
                    Log.library.error("Failed to persist artwork: \(error.localizedDescription, privacy: .public)")
                }
            }
            return image
        } catch {
            return nil
        }
    }

    nonisolated static func decodeImage(at url: URL) -> UIImage? {
        // CGImageSource logs a noisy IIOImageSource error for missing files.
        // Albums without cached artwork are normal, so check first.
        guard FileManager.default.fileExists(atPath: url.path),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return decodeImage(source: source)
    }

    nonisolated static func decodeImage(data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decodeImage(source: source)
    }

    /// Decodes (and if needed downsamples) the image now, so drawing it later
    /// doesn't decode on the main thread.
    private nonisolated static func decodeImage(source: CGImageSource) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}

/// Runs at most `limit` operations at once; the rest wait their turn.
actor AsyncLimiter {
    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = limit
    }

    func run<T: Sendable>(_ operation: @Sendable () async -> T) async -> T {
        await acquire()
        defer { release() }
        return await operation()
    }

    private func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty {
            running -= 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}
