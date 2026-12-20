//
//  LCDebugStudioManager.swift
//  LiveContainerSwiftUI
//
//  Localhost/LAN SSE client and connection lifecycle controller communicating with
//  LCDebugAgent inside the running guest app.
//

import Foundation
import Observation

// MARK: - Main Connection & Coordination Controller

private struct LCDebugSessionFilePayload: Decodable, Sendable {
    let pid: Int
    let localPort: Int
    let authToken: String?
}

private enum LCDecodedSSEMessage: Sendable {
    case telemetry(LCDebugStatusSnapshot)
    case log(LCDebugLogEntry)
    case network(LCDebugNetworkEntry)
    case uiEvent(LCDebugUIEventEntry)
    case tap(LCDebugSelectedView)
    case trace(LCDebugTraceEventEntry)
    case script(LCDebugScriptEventEntry)
}

private actor LCSSEBatchBuffer {
    private var pending: [LCDecodedSSEMessage] = []
    private var flushTask: Task<Void, Never>?
    private let onFlush: @Sendable ([LCDecodedSSEMessage]) async -> Void

    init(onFlush: @escaping @Sendable ([LCDecodedSSEMessage]) async -> Void) {
        self.onFlush = onFlush
        self.pending.reserveCapacity(32)
    }

    func append(_ message: LCDecodedSSEMessage) async {
        pending.append(message)
        let shouldFlushImmediately: Bool
        switch message {
        case .telemetry, .tap:
            shouldFlushImmediately = true
        default:
            shouldFlushImmediately = pending.count >= 16
        }

        if shouldFlushImmediately {
            await flushNow()
        } else if flushTask == nil {
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
                await self?.flushFromTimer()
            }
        }
    }

    private func flushFromTimer() async {
        flushTask = nil
        await flushNow()
    }

    func flushNow() async {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        await onFlush(batch)
    }

    func cancel() {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll()
    }
}

private final class LCSSEDataTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let onConnected: @Sendable () -> Void

    init(
        continuation: AsyncThrowingStream<Data, Error>.Continuation,
        onConnected: @escaping @Sendable () -> Void
    ) {
        self.continuation = continuation
        self.onConnected = onConnected
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            completionHandler(.cancel)
            continuation.finish(throwing: LCDebugClientError.httpStatus(http.statusCode, nil))
            return
        }
        onConnected()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !data.isEmpty {
            continuation.yield(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            continuation.finish(throwing: error)
        } else {
            continuation.finish()
        }
    }
}

@MainActor
@Observable
final class LCDebugStudioManager {
    var telemetryStore = LCDebugTelemetryStore()
    var consoleStore = LCDebugConsoleStore()
    var networkStore = LCDebugNetworkStore()
    var inspectorStore = LCDebugInspectorStore()

    var isConnected: Bool = false
    var isConnecting: Bool = false
    var connectionError: String? = nil
    var jitStatusBanner: String? = nil

    @ObservationIgnored var expectedPID: Int32 = 0
    @ObservationIgnored private var guestTerminated: Bool = false
    @ObservationIgnored private var consecutiveReconnectFailures: Int = 0
    @ObservationIgnored private var lastStatusSelectedView: LCDebugSelectedView? = nil
    @ObservationIgnored private nonisolated(unsafe) var connectionTask: Task<Void, Never>? = nil
    @ObservationIgnored private nonisolated(unsafe) var sseTask: Task<Void, Never>? = nil
    @ObservationIgnored let session: URLSession
    @ObservationIgnored let decoder = JSONDecoder()
    @ObservationIgnored let encoder = JSONEncoder()

    static let defaultRequestTimeout: TimeInterval = 12
    static let extendedRequestTimeout: TimeInterval = 35


    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = Self.extendedRequestTimeout
        config.timeoutIntervalForResource = 0
        self.session = URLSession(configuration: config)
    }

    var baseURL: URL? {
        guard telemetryStore.localPort > 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(telemetryStore.localPort)")
    }

    deinit {
        connectionTask?.cancel()
        sseTask?.cancel()
        session.invalidateAndCancel()
    }

    static func clearStaleSessionMetadata(forPID pid: Int32 = 0) {
        if let shared = UserDefaults.lcShared() {
            if pid <= 0 {
                shared.removeObject(forKey: "LCDebugActiveSession")
                shared.removeObject(forKey: "LCDebugPendingBundleID")
                shared.removeObject(forKey: "LCDebugPendingRelativePath")
            } else if let info = shared.dictionary(forKey: "LCDebugActiveSession"),
                      let storedPID = (info["pid"] as? NSNumber)?.intValue,
                      storedPID == Int(pid) {
                shared.removeObject(forKey: "LCDebugActiveSession")
                shared.removeObject(forKey: "LCDebugPendingBundleID")
                shared.removeObject(forKey: "LCDebugPendingRelativePath")
            }
        }
        if pid > 0, let fileURL = sessionFileURL(forPID: Int(pid)) {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private static func sessionFileURL(forPID pid: Int) -> URL? {
        guard pid > 0, let groupURL = LCSharedUtils.appGroupPath() else { return nil }
        return groupURL
            .appendingPathComponent("Library/Caches/LCDebugSessions", isDirectory: true)
            .appendingPathComponent("pid-\(pid).json")
    }

    private func discoverSession(expectedPID: Int32) -> (pid: Int, port: Int, token: String)? {
        if expectedPID > 0,
           let fileURL = Self.sessionFileURL(forPID: Int(expectedPID)),
           let data = try? Data(contentsOf: fileURL),
           let payload = try? decoder.decode(LCDebugSessionFilePayload.self, from: data),
           payload.pid == Int(expectedPID),
           payload.localPort > 0 {
            return (payload.pid, payload.localPort, payload.authToken ?? "")
        }

        if let info = UserDefaults.lcShared().dictionary(forKey: "LCDebugActiveSession"),
           let port = info["localPort"] as? Int, port > 0 {
            let sessionPID = info["pid"] as? Int ?? 0
            let token = info["authToken"] as? String ?? ""
            if expectedPID > 0 {
                if sessionPID == Int(expectedPID) {
                    return (sessionPID, port, token)
                }
            } else if sessionPID > 0 {
                return (sessionPID, port, token)
            }
        }
        return nil
    }

    func startConnecting(expectedPID: Int32) {
        disconnect(clearPersistedSession: false)
        self.expectedPID = expectedPID
        self.guestTerminated = false
        self.consecutiveReconnectFailures = 0
        self.connectionError = nil
        self.isConnecting = true
        self.telemetryStore.localPort = 0
        if expectedPID > 0 {
            telemetryStore.pid = Int(expectedPID)
        }

        connectionTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(25)
            while !Task.isCancelled && Date() < deadline {
                guard let self, !self.guestTerminated else { return }
                if expectedPID > 0 && self.isProcessDead(expectedPID) {
                    self.stopForDeadGuest(message: "Guest process (PID \(expectedPID)) exited.")
                    return
                }
                if let discovered = self.discoverSession(expectedPID: expectedPID) {
                    self.telemetryStore.localPort = discovered.port
                    self.telemetryStore.pid = discovered.pid
                    if !discovered.token.isEmpty {
                        self.telemetryStore.authToken = discovered.token
                    }
                    if await self.bootstrapConnection() {
                        self.isConnecting = false
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
            guard let self, !Task.isCancelled, !self.isConnected, !self.guestTerminated else { return }
            self.isConnecting = false
            self.connectionError = "Timed out connecting to Debug Agent (PID \(expectedPID)). Tap Retry to reconnect."
        }
    }

    func reconnect() {
        startConnecting(expectedPID: expectedPID)
    }

    @MainActor
    func waitWhileConnecting(timeoutSeconds: Double = 6.0) async -> Bool {
        if isConnected {
            return true
        }
        guard isConnecting else {
            return false
        }
        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        while Date() < deadline {
            if isConnected {
                return true
            }
            if !isConnecting || connectionError != nil || guestTerminated {
                return false
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return isConnected
    }

    func markGuestExited(pid: Int32? = nil) {
        guestTerminated = true
        let targetPID = pid ?? (expectedPID > 0 ? expectedPID : Int32(telemetryStore.pid))
        stopForDeadGuest(
            message: targetPID > 0 ? "Guest process (PID \(targetPID)) exited." : "Guest process exited."
        )
        Self.clearStaleSessionMetadata(forPID: targetPID)
    }

    func disconnect(clearPersistedSession: Bool = true) {
        connectionTask?.cancel()
        connectionTask = nil
        sseTask?.cancel()
        sseTask = nil
        isConnected = false
        isConnecting = false
        consecutiveReconnectFailures = 0
        if clearPersistedSession {
            let pidToClear = expectedPID > 0 ? expectedPID : Int32(telemetryStore.pid)
            telemetryStore.localPort = 0
            Self.clearStaleSessionMetadata(forPID: pidToClear)
        }
    }

    private func stopForDeadGuest(message: String) {
        connectionTask?.cancel()
        connectionTask = nil
        sseTask?.cancel()
        sseTask = nil
        isConnected = false
        isConnecting = false
        telemetryStore.localPort = 0
        connectionError = message
    }

    private func isProcessDead(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        errno = 0
        if kill(pid, 0) != 0 && errno == ESRCH {
            return true
        }
        errno = 0
        if getpgid(pid) < 0 && errno == ESRCH {
            return true
        }
        return false
    }

    private func bootstrapConnection() async -> Bool {
        guard let base = baseURL else { return false }
        guard let status: LCDebugStatusSnapshot = await fetchJSON(url: base.appendingPathComponent("api/status")) else {
            return false
        }
        if expectedPID > 0, let actualPID = status.pid, actualPID != Int(expectedPID) {
            return false
        }
        apply(status: status)
        isConnected = true
        connectionError = nil
        await fetchInitialCollections(base: base)
        await loadNetworkSettings()
        startSSEStream()
        return true
    }

    func refreshStatusAndSnapshots() async {
        guard let base = baseURL else { return }
        if let status: LCDebugStatusSnapshot = await fetchJSON(url: base.appendingPathComponent("api/status")) {
            apply(status: status)
            isConnected = true
            connectionError = nil
        }
        await fetchInitialCollections(base: base)
    }

    private func fetchInitialCollections(base: URL) async {
        async let logsFetch: [LCDebugLogEntry]? = fetchJSON(url: base.appendingPathComponent("api/logs"))
        async let netFetch: [LCDebugNetworkEntry]? = fetchJSON(url: base.appendingPathComponent("api/network"))
        async let evFetch: [LCDebugUIEventEntry]? = fetchJSON(url: base.appendingPathComponent("api/events"))

        if let initialLogs = await logsFetch {
            consoleStore.replaceAll(initialLogs)
        }
        if let initialNet = await netFetch {
            networkStore.replaceAll(initialNet)
        }
        if let initialEvents = await evFetch {
            inspectorStore.replaceEvents(initialEvents)
        }
    }

    private nonisolated static func makeSSEChunkStream(
        session: URLSession,
        request: URLRequest,
        onConnected: @escaping @Sendable () -> Void
    ) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let delegate = LCSSEDataTaskDelegate(continuation: continuation, onConnected: onConnected)
            let task = session.dataTask(with: request)
            task.delegate = delegate
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
            task.resume()
        }
    }

    private func startSSEStream() {
        sseTask?.cancel()
        let session = self.session

        sseTask = Task.detached(priority: .utility) { [weak self] in
            let bgDecoder = JSONDecoder()
            var retryAttempt = 0

            while !Task.isCancelled {
                guard let req = await self?.makeStreamRequest() else {
                    break
                }

                let batchBuffer = LCSSEBatchBuffer { [weak self] batch in
                    await MainActor.run { [weak self] in
                        self?.applySSEBatch(batch)
                    }
                }

                var receivedConnected = false
                do {
                    let stream = Self.makeSSEChunkStream(session: session, request: req) { [weak self] in
                        Task { @MainActor [weak self] in
                            self?.isConnected = true
                            self?.connectionError = nil
                            self?.consecutiveReconnectFailures = 0
                        }
                    }

                    var currentEvent = "message"
                    var dataLines: [String] = []
                    var lineBuffer = Data()
                    lineBuffer.reserveCapacity(1024)

                    func handleDecodedLine(_ line: String) async {
                        if line.isEmpty {
                            if !dataLines.isEmpty {
                                let joined = dataLines.joined(separator: "\n")
                                if let decoded = Self.decodeSSEEvent(name: currentEvent, jsonString: joined, decoder: bgDecoder) {
                                    await batchBuffer.append(decoded)
                                }
                            }
                            currentEvent = "message"
                            dataLines.removeAll(keepingCapacity: true)
                        } else if line.hasPrefix(":") {
                            // SSE comment / keepalive
                        } else if line.hasPrefix("event:") {
                            currentEvent = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                        } else if line.hasPrefix("data:") {
                            var payload = String(line.dropFirst(5))
                            if payload.hasPrefix(" ") {
                                payload.removeFirst()
                            }
                            dataLines.append(payload)
                        }
                    }

                    for try await chunk in stream {
                        if Task.isCancelled { break }
                        if !receivedConnected {
                            receivedConnected = true
                            retryAttempt = 0
                        }

                        var sliceStart = chunk.startIndex
                        while let lfIndex = chunk[sliceStart...].firstIndex(of: 0x0A) {
                            if lineBuffer.isEmpty {
                                var lineSlice = chunk[sliceStart..<lfIndex]
                                if lineSlice.last == 0x0D {
                                    lineSlice = lineSlice.dropLast()
                                }
                                await handleDecodedLine(String(decoding: lineSlice, as: UTF8.self))
                            } else {
                                lineBuffer.append(contentsOf: chunk[sliceStart..<lfIndex])
                                if lineBuffer.last == 0x0D {
                                    lineBuffer.removeLast()
                                }
                                let line = String(decoding: lineBuffer, as: UTF8.self)
                                lineBuffer.removeAll(keepingCapacity: true)
                                await handleDecodedLine(line)
                            }
                            sliceStart = chunk.index(after: lfIndex)
                        }
                        if sliceStart < chunk.endIndex {
                            lineBuffer.append(contentsOf: chunk[sliceStart..<chunk.endIndex])
                        }
                    }

                    // Handle any final trailing event if the stream closed cleanly after a non-empty line
                    if !lineBuffer.isEmpty {
                        if lineBuffer.last == 0x0D {
                            lineBuffer.removeLast()
                        }
                        await handleDecodedLine(String(decoding: lineBuffer, as: UTF8.self))
                        lineBuffer.removeAll(keepingCapacity: true)
                    }
                    if !dataLines.isEmpty {
                        await handleDecodedLine("")
                    }
                    await batchBuffer.flushNow()

                    if !Task.isCancelled {
                        await MainActor.run { [weak self] in
                            guard let self, !self.guestTerminated else { return }
                            self.isConnected = false
                            self.connectionError = "Live stream closed. Reconnecting…"
                        }
                    }
                } catch {
                    await batchBuffer.cancel()
                    if Task.isCancelled { break }
                    await MainActor.run { [weak self] in
                        guard let self, !self.guestTerminated else { return }
                        self.isConnected = false
                        self.connectionError = "Live stream disconnected. Reconnecting…"
                    }
                }

                await batchBuffer.cancel()
                if Task.isCancelled { break }

                retryAttempt += 1
                let delaySeconds = min(retryAttempt, 4)
                try? await Task.sleep(for: .seconds(delaySeconds))
                if Task.isCancelled { break }

                let stillAlive = await self?.refreshForReconnect() ?? false
                if !stillAlive {
                    break
                }
            }
        }
    }

    private func makeStreamRequest() -> URLRequest? {
        guard !guestTerminated, let base = baseURL else { return nil }
        var req = authorizedRequest(url: base.appendingPathComponent("api/stream"))
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.timeoutInterval = 3600
        return req
    }

    private func refreshForReconnect() async -> Bool {
        if guestTerminated {
            stopForDeadGuest(message: "Guest process exited.")
            return false
        }

        let targetPID = expectedPID > 0 ? expectedPID : Int32(telemetryStore.pid)
        if isProcessDead(targetPID) {
            stopForDeadGuest(message: "Guest process (PID \(targetPID)) exited.")
            return false
        }

        if let discovered = discoverSession(expectedPID: targetPID) {
            if discovered.port > 0 {
                telemetryStore.localPort = discovered.port
            }
            if !discovered.token.isEmpty {
                telemetryStore.authToken = discovered.token
            }
        }

        guard let base = baseURL else {
            stopForDeadGuest(message: "Debug session closed.")
            return false
        }

        if let status: LCDebugStatusSnapshot = await fetchJSON(url: base.appendingPathComponent("api/status")) {
            if targetPID > 0, let actualPID = status.pid, actualPID != Int(targetPID) {
                stopForDeadGuest(message: "Guest process (PID \(targetPID)) exited.")
                return false
            }
            consecutiveReconnectFailures = 0
            apply(status: status)
            isConnected = true
            connectionError = nil
            await fetchInitialCollections(base: base)
            return baseURL != nil && !guestTerminated
        }

        consecutiveReconnectFailures += 1
        if guestTerminated || isProcessDead(targetPID) {
            stopForDeadGuest(
                message: targetPID > 0 ? "Guest process (PID \(targetPID)) exited." : "Guest process exited."
            )
            return false
        }

        if consecutiveReconnectFailures >= 5 {
            stopForDeadGuest(
                message: targetPID > 0
                    ? "Guest process (PID \(targetPID)) is no longer reachable. Tap Retry to reconnect."
                    : "Debug Agent is no longer reachable. Tap Retry to reconnect."
            )
            return false
        }

        return baseURL != nil && !guestTerminated
    }

    private nonisolated static func decodeSSEEvent(name: String, jsonString: String, decoder: JSONDecoder) -> LCDecodedSSEMessage? {
        guard let data = jsonString.data(using: .utf8) else { return nil }
        switch name {
        case "telemetry":
            return (try? decoder.decode(LCDebugStatusSnapshot.self, from: data)).map(LCDecodedSSEMessage.telemetry)
        case "log":
            return (try? decoder.decode(LCDebugLogEntry.self, from: data)).map(LCDecodedSSEMessage.log)
        case "network":
            return (try? decoder.decode(LCDebugNetworkEntry.self, from: data)).map(LCDecodedSSEMessage.network)
        case "uievent":
            return (try? decoder.decode(LCDebugUIEventEntry.self, from: data)).map(LCDecodedSSEMessage.uiEvent)
        case "tap":
            return (try? decoder.decode(LCDebugSelectedView.self, from: data)).map(LCDecodedSSEMessage.tap)
        case "trace":
            return (try? decoder.decode(LCDebugTraceEventEntry.self, from: data)).map(LCDecodedSSEMessage.trace)
        case "script":
            if let decoded = try? decoder.decode(LCDebugScriptEventEntry.self, from: data) {
                return .script(decoded)
            }
            return .script(LCDebugScriptEventEntry(message: jsonString))
        default:
            return nil
        }
    }

    private func applySSEBatch(_ batch: [LCDecodedSSEMessage]) {
        var newLogs: [LCDebugLogEntry] = []
        var newNets: [LCDebugNetworkEntry] = []
        var newEvents: [LCDebugUIEventEntry] = []
        var newTraces: [LCDebugTraceEventEntry] = []
        var newScriptEvents: [LCDebugScriptEventEntry] = []

        for msg in batch {
            switch msg {
            case .telemetry(let status):
                apply(status: status)
            case .log(let entry):
                newLogs.append(entry)
            case .network(let entry):
                newNets.append(entry)
            case .uiEvent(let entry):
                newEvents.append(entry)
            case .tap(let view):
                lastStatusSelectedView = view
                inspectorStore.selectedView = view
            case .trace(let traceEvent):
                newTraces.append(traceEvent)
            case .script(let scriptEvent):
                newScriptEvents.append(scriptEvent)
            }
        }

        consoleStore.appendBatch(newLogs)
        networkStore.applyUpserts(newNets)
        inspectorStore.prependEvents(newEvents)
        inspectorStore.appendTraceEvents(newTraces)
        inspectorStore.appendScriptEvents(newScriptEvents)
    }

    private func apply(status: LCDebugStatusSnapshot) {
        if let p = status.pid { telemetryStore.pid = p }
        if let lp = status.localPort { telemetryStore.localPort = lp }
        if let lanP = status.lanPort { telemetryStore.lanPort = lanP }
        if let lanEn = status.lanEnabled { telemetryStore.isMacLANEnabled = lanEn }
        if let ip = status.lanIP { telemetryStore.lanIP = ip }
        if let token = status.authToken, !token.isEmpty { telemetryStore.authToken = token }
        if let cpu = status.cpuPercent { telemetryStore.cpuPercent = cpu }
        if let mem = status.memoryMB { telemetryStore.memoryMB = mem }
        if let f = status.fps { telemetryStore.fps = f }
        if let tc = status.threadCount { telemetryStore.threadCount = tc }
        if let jit = status.isJIT { telemetryStore.isJIT = jit }
        if let xr = status.xrayEnabled { telemetryStore.isXRayEnabled = xr }
        if let ti = status.tapInspectEnabled { telemetryStore.isTapInspectEnabled = ti }
        if let nm = status.notificationMonitorEnabled { telemetryStore.isNotificationMonitorEnabled = nm }
        if let np = status.networkPaused {
            if telemetryStore.networkPaused != np {
                telemetryStore.networkPaused = np
            }
            if networkStore.settings.paused != np {
                networkStore.settings.paused = np
            }
        }
        if let nr = status.networkRedactSensitive, networkStore.settings.redactSensitive != nr {
            networkStore.settings.redactSensitive = nr
        }
        if let sv = status.selectedView, sv != lastStatusSelectedView {
            lastStatusSelectedView = sv
            inspectorStore.selectedView = sv
        }
    }

    func refreshStatusOnly() async {
        guard let base = baseURL else { return }
        if let status: LCDebugStatusSnapshot = await fetchJSON(url: base.appendingPathComponent("api/status")) {
            apply(status: status)
        }
    }

    func authorizedRequest(
        url: URL,
        method: String = "GET",
        contentType: String? = nil,
        timeout: TimeInterval = defaultRequestTimeout
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        let token = telemetryStore.authToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    func sendJSONValue(request: URLRequest) async throws -> LCJSONValue {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            if (http.statusCode == 400 || http.statusCode == 404 || http.statusCode == 422 || http.statusCode == 504),
               let decoded = try? decoder.decode(LCJSONValue.self, from: data) {
                return decoded
            }
            let bodyPreview = String(decoding: data.prefix(256), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LCDebugClientError.httpStatus(http.statusCode, bodyPreview.isEmpty ? nil : bodyPreview)
        }
        do {
            return try decoder.decode(LCJSONValue.self, from: data)
        } catch {
            throw LCDebugClientError.decodingFailed(error.localizedDescription)
        }
    }

    func sendAndDecode<T: Decodable>(request: URLRequest, as type: T.Type) async throws -> T {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let bodyPreview = String(decoding: data.prefix(256), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LCDebugClientError.httpStatus(http.statusCode, bodyPreview.isEmpty ? nil : bodyPreview)
        }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw LCDebugClientError.decodingFailed(error.localizedDescription)
        }
    }

    func sendAndDecodeAllowing400<T: Decodable>(request: URLRequest, as type: T.Type) async throws -> T {
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) && http.statusCode != 400 {
            let bodyPreview = String(decoding: data.prefix(256), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw LCDebugClientError.httpStatus(http.statusCode, bodyPreview.isEmpty ? nil : bodyPreview)
        }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw LCDebugClientError.decodingFailed(error.localizedDescription)
        }
    }

    func fetchJSON<T: Decodable>(url: URL) async -> T? {
        do {
            let (data, response) = try await session.data(for: authorizedRequest(url: url))
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            return try decoder.decode(T.self, from: data)
        } catch {
            return nil
        }
    }

    func postAction(_ body: [String: Any]) async {
        guard let base = baseURL else { return }
        var req = authorizedRequest(
            url: base.appendingPathComponent("api/action"),
            method: "POST",
            contentType: "application/json"
        )
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        _ = try? await session.data(for: req)
    }
}
