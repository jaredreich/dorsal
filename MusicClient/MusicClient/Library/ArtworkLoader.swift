import Foundation
import ImageIO
import Observation
import UIKit

@MainActor
@Observable
final class ArtworkLoader {
    private(set) var generations: [String: Int] = [:]
    private(set) var epoch = 0

    @ObservationIgnored private let mediaStore: MediaStore
    @ObservationIgnored private let musicService: MusicService
    @ObservationIgnored private let urlSession: URLSession
    @ObservationIgnored private let memoryCache = NSCache<NSString, UIImage>()
    @ObservationIgnored private var inFlight: [String: Task<UIImage?, Never>] = [:]
    @ObservationIgnored private let networkLimit = AsyncLimiter(limit: 4)
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?
    @ObservationIgnored var artworkRevision: (String) -> String? = { _ in nil }

    nonisolated static let maximumPixelSize = 600

    init(mediaStore: MediaStore, musicService: MusicService, urlSession: URLSession? = nil) {
        self.mediaStore = mediaStore
        self.musicService = musicService
        self.urlSession = urlSession ?? {
            let configuration = URLSessionConfiguration.default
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

    func reset() {
        memoryCache.removeAllObjects()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        generations.removeAll()
        epoch += 1
    }

    private func memoryCachedImage(for albumID: String) -> UIImage? {
        memoryCache.object(forKey: albumID as NSString)
    }

    func cachedOrStoredImage(for albumID: String) -> UIImage? {
        guard !albumID.isEmpty else { return nil }
        if let image = memoryCachedImage(for: albumID) { return image }
        guard let image = Self.decodeImage(at: mediaStore.artworkURL(albumID: albumID)) else { return nil }
        store(image, for: albumID)
        return image
    }

    func image(for albumID: String) async -> UIImage? {
        guard !albumID.isEmpty else { return nil }
        if let image = memoryCachedImage(for: albumID) { return image }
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

    func prefetch(albumID: String) {
        guard !mediaStore.hasArtwork(albumID: albumID) else { return }
        Task { _ = await image(for: albumID) }
    }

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
            // Don't persist a server's placeholder for missing artwork.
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
        // Check existence first; CGImageSource logs noisy errors for missing artwork.
        guard FileManager.default.fileExists(atPath: url.path),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return decodeImage(source: source)
    }

    nonisolated static func decodeImage(data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return decodeImage(source: source)
    }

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
