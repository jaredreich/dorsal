import Foundation
import Observation
import os

@MainActor
@Observable
final class Downloader: NSObject {
    static let backgroundSessionIdentifier = "com.jaredreich.download"

    private(set) var activeSongIDs: Set<String> = []

    @ObservationIgnored let activityChanges = ChangeBroadcaster<Void>()

    @ObservationIgnored var backgroundSessionCompletionHandler: (() -> Void)?

    @ObservationIgnored private let musicService: MusicService
    @ObservationIgnored private let mediaStore: MediaStore
    @ObservationIgnored private let configuration: URLSessionConfiguration
    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var waiters: [String: [UUID: CheckedContinuation<URL, Error>]] = [:]

    @ObservationIgnored private lazy var urlSession: URLSession = {
        URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    init(musicService: MusicService, mediaStore: MediaStore, configuration: URLSessionConfiguration? = nil) {
        self.musicService = musicService
        self.mediaStore = mediaStore
        self.configuration = configuration ?? {
            let configuration = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
            configuration.isDiscretionary = false
            configuration.sessionSendsLaunchEvents = true
            return configuration
        }()
        super.init()
    }

    func resumeBackgroundSession() {
        _ = urlSession
    }

    func isDownloading(songID: String) -> Bool {
        activeSongIDs.contains(songID)
    }

    func download(_ song: Song, force: Bool = false) async throws -> URL {
        let songID = song.id
        if tasks[songID] == nil {
            // Check the cache first; a CarPlay cold start may not be signed in yet.
            if !force, let cached = mediaStore.cachedFileURL(for: songID) {
                return cached
            }
            guard let request = musicService.audioRequest(for: song) else {
                throw DownloadError.noRequest
            }
            let task = urlSession.downloadTask(with: request)
            let descriptor = DownloadTaskDescriptor(
                songID: songID,
                rootPath: canonicalRootPath(mediaStore.rootDirectory)
            )
            guard let description = String(data: try JSONEncoder().encode(descriptor), encoding: .utf8) else {
                throw DownloadError.failed
            }
            task.taskDescription = description
            tasks[songID] = task
            setActive(songID, true)
            task.resume()
        }
        return try await wait(for: songID)
    }

    func cancelAll() {
        for songID in Array(tasks.keys) {
            cancel(songID: songID)
        }
    }

    func cancel(songID: String) {
        guard let task = tasks.removeValue(forKey: songID) else { return }
        task.cancel()
        finish(songID, with: .failure(CancellationError()))
    }


    private func wait(for songID: String) async throws -> URL {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if tasks[songID] == nil, let cached = mediaStore.cachedFileURL(for: songID) {
                    continuation.resume(returning: cached)
                } else if tasks[songID] == nil {
                    continuation.resume(throwing: DownloadError.failed)
                } else {
                    waiters[songID, default: [:]][waiterID] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWait(songID: songID, waiterID: waiterID)
            }
        }
    }

    private func cancelWait(songID: String, waiterID: UUID) {
        guard let continuation = waiters[songID]?.removeValue(forKey: waiterID) else { return }
        if waiters[songID]?.isEmpty == true {
            waiters[songID] = nil
        }
        continuation.resume(throwing: CancellationError())
    }

    private func finish(_ songID: String, with result: Result<URL, Error>) {
        tasks[songID] = nil
        setActive(songID, false)
        let pending = waiters.removeValue(forKey: songID) ?? [:]
        for continuation in pending.values {
            continuation.resume(with: result)
        }
    }

    private func setActive(_ songID: String, _ isActive: Bool) {
        let changed = isActive ? activeSongIDs.insert(songID).inserted : activeSongIDs.remove(songID) != nil
        if changed {
            activityChanges.send(())
        }
    }


    private func isCurrent(songID: String, taskIdentifier: Int) -> Bool {
        tasks[songID]?.taskIdentifier == taskIdentifier
    }

    fileprivate func didDownload(songID: String, taskIdentifier: Int, rootPath: String, to url: URL) {
        guard rootPath == canonicalRootPath(mediaStore.rootDirectory) else {
            guard isCurrent(songID: songID, taskIdentifier: taskIdentifier) else { return }
            finish(songID, with: .failure(DownloadError.accountChanged))
            return
        }
        // Index after background relaunch too; finished tasks may predate this launch.
        mediaStore.registerCachedFile(url, songID: songID)
        guard isCurrent(songID: songID, taskIdentifier: taskIdentifier) else { return }
        finish(songID, with: .success(url))
    }

    fileprivate func didFail(songID: String, taskIdentifier: Int, error: Error) {
        guard isCurrent(songID: songID, taskIdentifier: taskIdentifier) else { return }
        finish(songID, with: .failure(error))
    }

    fileprivate func didFinishBackgroundEvents() {
        backgroundSessionCompletionHandler?()
        backgroundSessionCompletionHandler = nil
    }
}

enum DownloadError: Error, Equatable {
    case noRequest
    case httpStatus(Int)
    case accountChanged
    case failed
}

private struct DownloadTaskDescriptor: Codable, Sendable {
    let songID: String
    let rootPath: String
}

private func canonicalRootPath(_ url: URL) -> String {
    url.standardizedFileURL.path
}

extension Downloader: URLSessionDownloadDelegate {
    private nonisolated func descriptor(for task: URLSessionTask) -> DownloadTaskDescriptor? {
        guard let description = task.taskDescription,
              let data = description.data(using: .utf8) else { return nil }
        do {
            return try JSONDecoder().decode(DownloadTaskDescriptor.self, from: data)
        } catch {
            Log.downloads.error("Invalid download task descriptor: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let descriptor = descriptor(for: downloadTask) else { return }
        let songID = descriptor.songID
        let taskIdentifier = downloadTask.taskIdentifier
        guard descriptor.rootPath == canonicalRootPath(mediaStore.rootDirectory) else {
            Log.downloads.error("Discarding download for \(songID, privacy: .public) from another account")
            try? FileManager.default.removeItem(at: location)
            Task { @MainActor in self.didFail(songID: songID, taskIdentifier: taskIdentifier, error: DownloadError.accountChanged) }
            return
        }

        // URLSession treats HTTP error bodies as successful downloads; reject them.
        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200..<300).contains(httpResponse.statusCode) {
            let statusCode = httpResponse.statusCode
            Log.downloads.error("Download for \(songID, privacy: .public) failed with HTTP \(statusCode)")
            try? FileManager.default.removeItem(at: location)
            Task { @MainActor in self.didFail(songID: songID, taskIdentifier: taskIdentifier, error: DownloadError.httpStatus(statusCode)) }
            return
        }

        // The temporary file is deleted when this method returns, so move it now.
        let fileExtension = Self.fileExtension(for: downloadTask.response)
        let songsDirectory = URL(fileURLWithPath: descriptor.rootPath, isDirectory: true)
            .appendingPathComponent("songs", isDirectory: true)
        let destination = songsDirectory.appendingPathComponent("\(songID).\(fileExtension)")
        let fileManager = FileManager.default
        do {
            let directory = destination.deletingLastPathComponent()
            if let existing = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                for file in existing where file.deletingPathExtension().lastPathComponent == songID {
                    try? fileManager.removeItem(at: file)
                }
            }
            try fileManager.moveItem(at: location, to: destination)
            Log.downloads.debug("Cached \(destination.lastPathComponent, privacy: .public)")
            Task { @MainActor in
                self.didDownload(songID: songID, taskIdentifier: taskIdentifier, rootPath: descriptor.rootPath, to: destination)
            }
        } catch {
            Log.downloads.error("Moving download for \(songID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in self.didFail(songID: songID, taskIdentifier: taskIdentifier, error: error) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let descriptor = descriptor(for: task) else { return }
        let songID = descriptor.songID
        let statusCode = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        let requestURL = task.originalRequest?.url?.redactedForLogging ?? "nil"
        Log.downloads.error("Download for \(songID, privacy: .public) failed: \(error.localizedDescription, privacy: .public), status=\(statusCode), url=\(requestURL, privacy: .private)")
        let taskIdentifier = task.taskIdentifier
        Task { @MainActor in self.didFail(songID: songID, taskIdentifier: taskIdentifier, error: error) }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        Task { @MainActor in self.didFinishBackgroundEvents() }
    }

    nonisolated static func fileExtension(for response: URLResponse?) -> String {
        if let mimeType = response?.mimeType {
            return fileExtension(forMimeType: mimeType)
        }
        if let suggestedName = response?.suggestedFilename,
           let ext = suggestedName.split(separator: ".").last {
            return String(ext).lowercased()
        }
        return "m4a"
    }

    nonisolated static func fileExtension(forMimeType mimeType: String) -> String {
        switch mimeType.lowercased() {
        case "audio/mp4", "audio/aac", "audio/x-m4a", "audio/mp4a-latm": return "m4a"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/ogg", "audio/vorbis": return "ogg"
        case "audio/opus": return "opus"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/x-aiff", "audio/aiff": return "aiff"
        case "audio/webm": return "webm"
        default: return "m4a"
        }
    }
}
