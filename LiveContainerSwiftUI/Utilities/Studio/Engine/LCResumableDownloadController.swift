//
//  LCResumableDownloadController.swift
//  LiveContainerSwiftUI
//
//  Shared thread-safe extraction progress box and streaming pause/resume
//  HTTPS download controller for Studio SDK and Toolchain artifacts.
//

import Foundation

// MARK: - Download Errors

enum LCResumableDownloadError: LocalizedError, Sendable {
    case httpError(statusCode: Int, filename: String)
    case saveFailed(artifactLabel: String, detail: String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .httpError(let statusCode, let filename):
            return "Server returned HTTP \(statusCode) for \(filename)."
        case .saveFailed(let artifactLabel, let detail):
            return "Failed to save downloaded \(artifactLabel): \(detail)"
        case .networkError(let detail):
            return detail
        }
    }
}

// MARK: - Thread-Safe Extraction Progress Box

final class LCResumableProgressBox: @unchecked Sendable {
    let progress = Progress(totalUnitCount: 100)
    private let lock = NSLock()
    private var _isExtracting = false

    var isExtracting: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isExtracting
        }
        set {
            lock.lock()
            _isExtracting = newValue
            lock.unlock()
        }
    }

    var fractionCompleted: Double {
        progress.fractionCompleted
    }

    func cancel() {
        progress.cancel()
    }
}

// MARK: - Streaming Pause / Resume Download Controller

final class LCResumableDownloadController: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let originalURL: URL
    private let destinationURL: URL
    private let fallbackExpectedBytes: Int64
    private let artifactLabel: String
    private let onProgress: @Sendable (Double, Int64, Int64) -> Void

    private var session: URLSession?
    private var activeTask: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<URL, Error>?
    private var resumeData: Data?
    private var isPausing = false
    private var isCancelled = false
    private var isFinished = false

    init(
        url: URL,
        destinationURL: URL,
        fallbackExpectedBytes: Int64 = 100 * 1024 * 1024,
        artifactLabel: String = "archive",
        onProgress: @escaping @Sendable (Double, Int64, Int64) -> Void
    ) {
        self.originalURL = url
        self.destinationURL = destinationURL
        self.fallbackExpectedBytes = max(1, fallbackExpectedBytes)
        self.artifactLabel = artifactLabel
        self.onProgress = onProgress
        super.init()
    }

    func start() async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = true
            config.timeoutIntervalForRequest = 60
            config.timeoutIntervalForResource = 3600
            config.httpAdditionalHeaders = [
                "User-Agent": "LiveContainerStudio/1.0 (iOS; LiveContainer)"
            ]

            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let createdSession = URLSession(configuration: config, delegate: self, delegateQueue: queue)
            let downloadTask = createdSession.downloadTask(with: originalURL)

            lock.lock()
            if isCancelled {
                lock.unlock()
                createdSession.invalidateAndCancel()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.session = createdSession
            self.activeTask = downloadTask
            self.continuation = continuation
            lock.unlock()

            downloadTask.resume()
        }
    }

    func pause() {
        lock.lock()
        guard !isFinished, !isCancelled, let task = activeTask else {
            lock.unlock()
            return
        }
        isPausing = true
        activeTask = nil
        lock.unlock()

        task.cancel { [weak self] data in
            guard let self else { return }
            self.lock.lock()
            if let data, !data.isEmpty {
                self.resumeData = data
            }
            self.lock.unlock()
        }
    }

    func resume() {
        lock.lock()
        guard !isFinished, !isCancelled, let session else {
            lock.unlock()
            return
        }
        isPausing = false
        let saved = resumeData
        resumeData = nil
        let newTask: URLSessionDownloadTask
        if let saved, !saved.isEmpty {
            newTask = session.downloadTask(withResumeData: saved)
        } else {
            newTask = session.downloadTask(with: originalURL)
        }
        activeTask = newTask
        lock.unlock()

        newTask.resume()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        isPausing = false
        let task = activeTask
        activeTask = nil
        let sess = session
        session = nil
        resumeData = nil
        let cont = finishLocked()
        lock.unlock()

        task?.cancel()
        sess?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finishLocked() -> CheckedContinuation<URL, Error>? {
        guard !isFinished else { return nil }
        isFinished = true
        let cont = continuation
        continuation = nil
        return cont
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        } else {
            fraction = min(0.95, Double(totalBytesWritten) / Double(fallbackExpectedBytes))
        }
        onProgress(fraction, totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            lock.lock()
            let sess = self.session
            self.session = nil
            self.activeTask = nil
            let cont = finishLocked()
            lock.unlock()
            sess?.invalidateAndCancel()
            cont?.resume(throwing: LCResumableDownloadError.httpError(
                statusCode: http.statusCode,
                filename: originalURL.lastPathComponent
            ))
            return
        }

        let fm = FileManager()
        do {
            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: location, to: destinationURL)

            lock.lock()
            let sess = self.session
            self.session = nil
            self.activeTask = nil
            let cont = finishLocked()
            lock.unlock()
            sess?.finishTasksAndInvalidate()
            cont?.resume(returning: destinationURL)
        } catch {
            lock.lock()
            let sess = self.session
            self.session = nil
            self.activeTask = nil
            let cont = finishLocked()
            lock.unlock()
            sess?.invalidateAndCancel()
            cont?.resume(throwing: LCResumableDownloadError.saveFailed(
                artifactLabel: artifactLabel,
                detail: error.localizedDescription
            ))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError

        lock.lock()
        if isPausing && !isCancelled {
            if resumeData == nil,
               let fallbackData = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
               !fallbackData.isEmpty {
                resumeData = fallbackData
            }
            lock.unlock()
            return
        }
        let cancelled = isCancelled || (error as? URLError)?.code == .cancelled
        let sess = self.session
        self.session = nil
        self.activeTask = nil
        let cont = finishLocked()
        lock.unlock()

        sess?.invalidateAndCancel()
        if cancelled {
            cont?.resume(throwing: CancellationError())
        } else {
            cont?.resume(throwing: LCResumableDownloadError.networkError(error.localizedDescription))
        }
    }
}
