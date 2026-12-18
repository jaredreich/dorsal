import Foundation
import Observation
import os

/// Downloads song audio into the MediaStore with a background URLSession.
///
/// - One URLSession task per song, however many callers wait for it.
/// - Each caller's wait is cancelled by cancelling its own task; the download
///   keeps going for any other caller (and is still cached when it finishes).
/// - `cancel(songID:)` stops the download and fails every waiter.
/// - Every terminal path (success, HTTP error, transport error, cancellation,
///   file-move failure) resumes every waiter exactly once.
@MainActor
@Observable
final class Downloader: NSObject {
    static let backgroundSessionIdentifier = "com.jaredreich.download"

    /// Songs with a download task in flight.
    private(set) var activeSongIDs: Set<String> = []
    /// Fraction downloaded per active song, updated at most ~5 times a second.
    private(set) var progress: [String: Double] = [:]

    /// Sends whenever `activeSongIDs` changes.
    @ObservationIgnored let activityChanges = ChangeBroadcaster<Void>()

    /// Set by the app delegate when iOS relaunches the app for background
    /// session events; called once they've all been delivered.
    @ObservationIgnored var backgroundSessionCompletionHandler: (() -> Void)?

    @ObservationIgnored private let musicService: MusicService
    @ObservationIgnored private let mediaStore: MediaStore
    @ObservationIgnored private let configuration: URLSessionConfiguration
    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
    @ObservationIgnored private var waiters: [String: [UUID: CheckedContinuation<URL, Error>]] = [:]
    @ObservationIgnored private let progressThrottle = ProgressThrottle()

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

    /// Creates the background session so iOS can deliver events for downloads
    /// that finished while the app wasn't running.
    func resumeBackgroundSession() {
        _ = urlSession
    }

    func isDownloading(songID: String) -> Bool {
        activeSongIDs.contains(songID)
    }

    /// Returns the cached file, downloading it first if needed. With `force`,
    /// downloads a fresh copy even when one is cached (the old file stays in
    /// place until the new one has arrived).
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
            task.taskDescription = songID
            tasks[songID] = task
            progress[songID] = 0
            setActive(songID, true)
            task.resume()
        }
        return try await wait(for: songID)
    }

    /// Stops every download (account switch or sign-out).
    func cancelAll() {
        for songID in Array(tasks.keys) {
            cancel(songID: songID)
        }
    }

    /// Stops the song's download and fails everyone waiting for it.
    func cancel(songID: String) {
        guard let task = tasks.removeValue(forKey: songID) else { return }
        task.cancel()
        finish(songID, with: .failure(CancellationError()))
    }

    // MARK: - Waiting

    private func wait(for songID: String) async throws -> URL {
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else if tasks[songID] == nil, let cached = mediaStore.cachedFileURL(for: songID) {
                    // Finished between the caller's check and now.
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
        progress[songID] = nil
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

    // MARK: - Delegate results (main actor)

    /// Whether `taskIdentifier` is the song's current task (not a cancelled or
    /// replaced one).
    private func isCurrent(songID: String, taskIdentifier: Int) -> Bool {
        tasks[songID]?.taskIdentifier == taskIdentifier
    }

    fileprivate func didDownload(songID: String, taskIdentifier: Int, to url: URL) {
        // Always index the file: after a background relaunch, finished downloads
        // arrive for tasks this launch never started.
        mediaStore.registerCachedFile(url, songID: songID)
        guard isCurrent(songID: songID, taskIdentifier: taskIdentifier) else { return }
        finish(songID, with: .success(url))
    }

    fileprivate func didFail(songID: String, taskIdentifier: Int, error: Error) {
        guard isCurrent(songID: songID, taskIdentifier: taskIdentifier) else { return }
        finish(songID, with: .failure(error))
    }

    fileprivate func didProgress(songID: String, taskIdentifier: Int, fraction: Double) {
        guard isCurrent(songID: songID, taskIdentifier: taskIdentifier) else { return }
        progress[songID] = fraction
    }

    fileprivate func didFinishBackgroundEvents() {
        backgroundSessionCompletionHandler?()
        backgroundSessionCompletionHandler = nil
    }
}

enum DownloadError: Error, Equatable {
    /// Not signed in, or the source couldn't build a request.
    case noRequest
    /// The server answered with a non-success status.
    case httpStatus(Int)
    /// The download ended without a file.
    case failed
}

// MARK: - URLSessionDownloadDelegate

extension Downloader: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let songID = downloadTask.taskDescription else { return }
        let taskIdentifier = downloadTask.taskIdentifier

        // URLSession reports HTTP error responses as successful downloads; the
        // body is an error page, not audio. Fail instead of caching it.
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
        let destination = mediaStore.destinationURL(songID: songID, fileExtension: fileExtension)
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
            Task { @MainActor in self.didDownload(songID: songID, taskIdentifier: taskIdentifier, to: destination) }
        } catch {
            Log.downloads.error("Moving download for \(songID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            Task { @MainActor in self.didFail(songID: songID, taskIdentifier: taskIdentifier, error: error) }
        }
    }

    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let songID = downloadTask.taskDescription, totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        guard progressThrottle.shouldReport(songID: songID, fraction: fraction) else { return }
        let taskIdentifier = downloadTask.taskIdentifier
        Task { @MainActor in self.didProgress(songID: songID, taskIdentifier: taskIdentifier, fraction: fraction) }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let songID = task.taskDescription else { return }
        progressThrottle.reset(songID: songID)
        guard let error else { return }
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

/// Limits progress reports to one per song every 0.2 s, plus completion.
private final class ProgressThrottle: Sendable {
    private let lastReport = OSAllocatedUnfairLock(initialState: [String: ContinuousClock.Instant]())

    func shouldReport(songID: String, fraction: Double) -> Bool {
        let now = ContinuousClock.now
        return lastReport.withLock { last in
            if fraction < 1, let previous = last[songID], now - previous < .milliseconds(200) {
                return false
            }
            last[songID] = now
            return true
        }
    }

    func reset(songID: String) {
        lastReport.withLock { $0[songID] = nil }
    }
}
