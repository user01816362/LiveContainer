//
//  LCAgentWebTools+SafeNetworking.swift
//  LiveContainerSwiftUI
//
//  SSRF/metadata URL validation, redirect header stripping, capped fetch, and
//  streaming SHA-256 download networking helpers.
//

import CryptoKit
import Foundation

extension LCAgentWebTools {
    // MARK: - URL Validation & Safe Networking

    static func validateSafeExternalURL(_ raw: String) throws -> URL {
        let url = try LCAgentEndpointValidator.validate(raw)
        guard let host = url.host else {
            throw LCAgentError.invalidEndpointURL("URL is missing a host.")
        }
        if isBlockedMetadataHost(host) {
            throw LCAgentError.invalidEndpointURL("Blocked access to cloud/instance metadata host '\(host)'.")
        }
        return url
    }

    private static func isBlockedMetadataHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host.hasSuffix(".") {
            host = String(host.dropLast())
        }
        if blockedMetadataHosts.contains(host) {
            return true
        }
        if host.hasSuffix(".metadata.google.internal") || host.hasPrefix("169.254.169.") {
            return true
        }
        return false
    }

    private static func isSameOrigin(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs,
              let lhsScheme = lhs.scheme?.lowercased(),
              let rhsScheme = rhs.scheme?.lowercased(),
              let lhsHost = lhs.host?.lowercased(),
              let rhsHost = rhs.host?.lowercased() else {
            return false
        }
        guard lhsScheme == rhsScheme, lhsHost == rhsHost else { return false }
        let lhsPort = lhs.port ?? (lhsScheme == "https" ? 443 : (lhsScheme == "http" ? 80 : nil))
        let rhsPort = rhs.port ?? (rhsScheme == "https" ? 443 : (rhsScheme == "http" ? 80 : nil))
        return lhsPort == rhsPort
    }

    private static func stripSensitiveHeaders(from request: inout URLRequest) {
        if let existing = request.allHTTPHeaderFields {
            for key in existing.keys where sensitiveRedirectHeadersLowercased.contains(key.lowercased()) {
                request.setValue(nil, forHTTPHeaderField: key)
            }
        }
        for header in sensitiveRedirectHeaderNames {
            request.setValue(nil, forHTTPHeaderField: header)
        }
    }

    static func stripQueryString(from rawURL: String) -> String {
        if var comps = URLComponents(string: rawURL) {
            comps.query = nil
            comps.fragment = nil
            if let cleaned = comps.string, !cleaned.isEmpty {
                return cleaned
            }
        }
        if let qIdx = rawURL.firstIndex(of: "?") {
            return String(rawURL[..<qIdx])
        }
        return rawURL
    }

    struct CappedFetchResult: Sendable {
        let data: Data
        let httpResponse: HTTPURLResponse
        let wasStreamTruncated: Bool
    }

    private final class CappedFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let maxBytes: Int
        private var buffer = Data()
        private var httpResponse: HTTPURLResponse?
        private var wasTruncated = false
        private var customError: Error?
        private var isCancelled = false
        private var activeTask: URLSessionDataTask?
        private var continuation: CheckedContinuation<CappedFetchResult, Error>?

        init(maxBytes: Int) {
            self.maxBytes = maxBytes
            super.init()
        }

        func start(task: URLSessionDataTask, continuation cont: CheckedContinuation<CappedFetchResult, Error>) {
            lock.lock()
            if isCancelled {
                lock.unlock()
                task.cancel()
                cont.resume(throwing: CancellationError())
                return
            }
            activeTask = task
            continuation = cont
            lock.unlock()
            task.resume()
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let task = activeTask
            lock.unlock()
            task?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url else {
                lock.lock()
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL("Redirect target URL is missing.")
                }
                lock.unlock()
                completionHandler(nil)
                return
            }
            do {
                _ = try LCAgentWebTools.validateSafeExternalURL(targetURL.absoluteString)
                var sanitizedRequest = request
                if !LCAgentWebTools.isSameOrigin(response.url, targetURL) {
                    LCAgentWebTools.stripSensitiveHeaders(from: &sanitizedRequest)
                }
                completionHandler(sanitizedRequest)
            } catch {
                lock.lock()
                if customError == nil {
                    customError = error
                }
                lock.unlock()
                completionHandler(nil)
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            lock.lock()
            if customError != nil {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                customError = LCAgentError.invalidEndpointURL("Received non-HTTP response.")
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            httpResponse = http
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var shouldCancel = false
            lock.lock()
            let remaining = maxBytes - buffer.count
            if remaining <= 0 {
                wasTruncated = true
                shouldCancel = true
            } else if data.count > remaining {
                buffer.append(data.prefix(remaining))
                wasTruncated = true
                shouldCancel = true
            } else {
                buffer.append(data)
            }
            lock.unlock()

            if shouldCancel {
                dataTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let cont = continuation
            continuation = nil
            let capturedError = customError
            let capturedResponse = httpResponse
            let capturedData = buffer
            let capturedTruncated = wasTruncated
            lock.unlock()

            guard let cont else { return }

            if let capturedError {
                cont.resume(throwing: capturedError)
                return
            }

            if capturedTruncated, let capturedResponse {
                cont.resume(returning: CappedFetchResult(
                    data: capturedData,
                    httpResponse: capturedResponse,
                    wasStreamTruncated: true
                ))
                return
            }

            if let error {
                cont.resume(throwing: error)
                return
            }

            guard let capturedResponse else {
                cont.resume(throwing: LCAgentError.invalidEndpointURL("No HTTP response received."))
                return
            }

            cont.resume(returning: CappedFetchResult(
                data: capturedData,
                httpResponse: capturedResponse,
                wasStreamTruncated: capturedTruncated
            ))
        }
    }

    static func performCappedFetch(request: URLRequest, maxBytes: Int) async throws -> CappedFetchResult {
        let delegate = CappedFetchDelegate(maxBytes: maxBytes)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = request.timeoutInterval
        config.timeoutIntervalForResource = max(30, request.timeoutInterval)
        config.httpCookieStorage = nil
        config.urlCache = nil

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    struct StreamingDownloadResult: Sendable {
        let httpResponse: HTTPURLResponse
        let bytesWritten: Int64
        let sha256: String
    }

    private final class StreamingDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let stagingURL: URL
        private let maxBytes: Int64
        private let fileLabel: String
        private let progressHandler: (@MainActor @Sendable (String, String) -> Void)?

        private var fileHandle: FileHandle?
        private var hasher = SHA256()
        private var bytesWritten: Int64 = 0
        private var expectedBytes: Int64 = -1
        private var httpResponse: HTTPURLResponse?
        private var customError: Error?
        private var lastProgressDate = Date.distantPast
        private var isCancelled = false
        private var activeTask: URLSessionDataTask?
        private var continuation: CheckedContinuation<StreamingDownloadResult, Error>?

        init(
            stagingURL: URL,
            maxBytes: Int64,
            fileLabel: String,
            progressHandler: (@MainActor @Sendable (String, String) -> Void)?
        ) {
            self.stagingURL = stagingURL
            self.maxBytes = maxBytes
            self.fileLabel = fileLabel
            self.progressHandler = progressHandler
            super.init()
        }

        func start(task: URLSessionDataTask, continuation cont: CheckedContinuation<StreamingDownloadResult, Error>) {
            lock.lock()
            if isCancelled {
                lock.unlock()
                task.cancel()
                cont.resume(throwing: CancellationError())
                return
            }
            activeTask = task
            continuation = cont
            lock.unlock()
            task.resume()
        }

        func cancel() {
            lock.lock()
            isCancelled = true
            let task = activeTask
            lock.unlock()
            task?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url else {
                lock.lock()
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL("Redirect target URL is missing.")
                }
                lock.unlock()
                completionHandler(nil)
                return
            }
            do {
                _ = try LCAgentWebTools.validateSafeExternalURL(targetURL.absoluteString)
                var sanitizedRequest = request
                if !LCAgentWebTools.isSameOrigin(response.url, targetURL) {
                    LCAgentWebTools.stripSensitiveHeaders(from: &sanitizedRequest)
                }
                completionHandler(sanitizedRequest)
            } catch {
                lock.lock()
                if customError == nil {
                    customError = error
                }
                lock.unlock()
                completionHandler(nil)
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            lock.lock()
            if customError != nil {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.unlock()

            guard let http = response as? HTTPURLResponse else {
                lock.lock()
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL("Received non-HTTP response.")
                }
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            guard (200...299).contains(http.statusCode) else {
                lock.lock()
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL("Download failed with HTTP \(http.statusCode).")
                }
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > maxBytes {
                lock.lock()
                if customError == nil {
                    customError = LCAgentError.invalidEndpointURL(
                        "Remote file size (\(LCAgentWebTools.formatBytes(http.expectedContentLength))) exceeds the 512 MB download limit."
                    )
                }
                lock.unlock()
                completionHandler(.cancel)
                return
            }

            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: stagingURL.path) {
                    try fm.removeItem(at: stagingURL)
                }
                fm.createFile(atPath: stagingURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: stagingURL)
                lock.lock()
                if customError != nil {
                    lock.unlock()
                    try? handle.close()
                    completionHandler(.cancel)
                    return
                }
                fileHandle = handle
                httpResponse = http
                expectedBytes = http.expectedContentLength
                lock.unlock()
                completionHandler(.allow)
            } catch {
                lock.lock()
                if customError == nil {
                    customError = error
                }
                lock.unlock()
                completionHandler(.cancel)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var shouldCancel = false
            var progressDetail: String? = nil

            lock.lock()
            let nextTotal = bytesWritten + Int64(data.count)
            if nextTotal > maxBytes {
                customError = LCAgentError.invalidEndpointURL("Download exceeded the 512 MB safety limit and was aborted.")
                shouldCancel = true
            } else if let handle = fileHandle {
                do {
                    try handle.write(contentsOf: data)
                    hasher.update(data: data)
                    bytesWritten = nextTotal

                    let now = Date()
                    if progressHandler != nil && now.timeIntervalSince(lastProgressDate) >= 0.35 {
                        lastProgressDate = now
                        if expectedBytes > 0 {
                            let pct = min(100, Int((Double(bytesWritten) / Double(expectedBytes) * 100.0).rounded()))
                            progressDetail = "\(pct)% · \(LCAgentWebTools.formatBytes(bytesWritten)) / \(LCAgentWebTools.formatBytes(expectedBytes))"
                        } else {
                            progressDetail = LCAgentWebTools.formatBytes(bytesWritten)
                        }
                    }
                } catch {
                    customError = error
                    shouldCancel = true
                }
            }
            lock.unlock()

            if shouldCancel {
                dataTask.cancel()
                return
            }

            if let detail = progressDetail, let handler = progressHandler {
                let label = fileLabel
                Task { @MainActor in
                    handler("Downloading \(label)…", detail)
                }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let cont = continuation
            continuation = nil
            let handle = fileHandle
            fileHandle = nil
            let capturedError = customError
            let capturedResponse = httpResponse
            let capturedBytes = bytesWritten
            let digest = hasher.finalize()
            lock.unlock()

            try? handle?.close()

            guard let cont else { return }

            if let capturedError {
                cont.resume(throwing: capturedError)
                return
            }
            if let error {
                cont.resume(throwing: error)
                return
            }
            guard let capturedResponse else {
                cont.resume(throwing: LCAgentError.invalidEndpointURL("No HTTP response received."))
                return
            }

            let hex = digest.map { String(format: "%02x", $0) }.joined()
            cont.resume(returning: StreamingDownloadResult(
                httpResponse: capturedResponse,
                bytesWritten: capturedBytes,
                sha256: hex
            ))
        }
    }

    static func performStreamingDownload(
        request: URLRequest,
        stagingURL: URL,
        maxBytes: Int64,
        fileLabel: String,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> StreamingDownloadResult {
        let delegate = StreamingDownloadDelegate(
            stagingURL: stagingURL,
            maxBytes: maxBytes,
            fileLabel: fileLabel,
            progressHandler: progressHandler
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 600
        config.httpCookieStorage = nil
        config.urlCache = nil

        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}
