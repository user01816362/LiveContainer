//
//  LCMCPClientManager+StreamableHTTPTransport.swift
//  LiveContainerSwiftUI
//
//  Streamable HTTP (2025-06-18) JSON-RPC 2.0 + SSE transport and discovery protocol engine.
//

import Foundation

extension LCMCPClientManager {
    private nonisolated static let userAgent = "LiveContainer-MCP/1.0"
    private nonisolated static let maxPaginationPages = 10
    private nonisolated static let maxToolsPerServer = 200
    private nonisolated static let maxResourcesPerServer = 200
    private nonisolated static let maxResponseBytes = 4 * 1024 * 1024
    private nonisolated static let maxControlResponseBytes = 65_536

    // MARK: - Protocol Engine (Streamable HTTP 2025-06-18)

    nonisolated static func performDiscovery(
        server: LCMCPServerConfig,
        token: String?
    ) async throws -> LCMCPDiscoveryResult {
        try await performStreamableHTTPDiscovery(server: server, token: token)
    }

    private nonisolated static func performStreamableHTTPDiscovery(
        server: LCMCPServerConfig,
        token: String?
    ) async throws -> LCMCPDiscoveryResult {
        let endpointURL = try validatedServerURL(server)
        try validateAuthTokenPresence(server: server, token: token)

        // 1. initialize
        let initParams: [String: Any] = [
            "protocolVersion": protocolVersion,
            "capabilities": [
                "roots": ["listChanged": false]
            ],
            "clientInfo": [
                "name": "LiveContainer",
                "version": "1.0"
            ]
        ]

        let (initResult, sessionId) = try await postStreamableRPC(
            url: endpointURL,
            server: server,
            token: token,
            sessionId: nil,
            requestID: 1,
            method: "initialize",
            params: initParams
        )

        let serverInfo = initResult["serverInfo"] as? [String: Any]
        let serverInfoName = serverInfo?["name"] as? String
        let serverInfoVersion = serverInfo?["version"] as? String
        let capabilities = initResult["capabilities"] as? [String: Any] ?? [:]
        let supportsResources = capabilities["resources"] != nil

        // 2. notifications/initialized (best-effort notification; HTTP 202/204/200 all valid)
        try? await postStreamableNotification(
            url: endpointURL,
            server: server,
            token: token,
            sessionId: sessionId,
            method: "notifications/initialized",
            params: nil
        )

        // 3. tools/list (with pagination)
        var rawTools: [[String: Any]] = []
        var cursor: String? = nil
        var reqId = 2
        for _ in 0..<maxPaginationPages {
            let params: [String: Any] = cursor.map { ["cursor": $0] } ?? [:]
            let (listResult, _) = try await postStreamableRPC(
                url: endpointURL,
                server: server,
                token: token,
                sessionId: sessionId,
                requestID: reqId,
                method: "tools/list",
                params: params
            )
            reqId += 1
            if let pageTools = listResult["tools"] as? [[String: Any]] {
                rawTools.append(contentsOf: pageTools)
            }
            if rawTools.count >= maxToolsPerServer {
                rawTools = Array(rawTools.prefix(maxToolsPerServer))
                break
            }
            if let next = listResult["nextCursor"] as? String, !next.isEmpty {
                cursor = next
            } else {
                break
            }
        }

        // 4. resources/list (only if advertised in capabilities)
        var rawResources: [[String: Any]] = []
        if supportsResources {
            var resCursor: String? = nil
            for _ in 0..<5 {
                let params: [String: Any] = resCursor.map { ["cursor": $0] } ?? [:]
                do {
                    let (resResult, _) = try await postStreamableRPC(
                        url: endpointURL,
                        server: server,
                        token: token,
                        sessionId: sessionId,
                        requestID: reqId,
                        method: "resources/list",
                        params: params
                    )
                    reqId += 1
                    if let pageResources = resResult["resources"] as? [[String: Any]] {
                        rawResources.append(contentsOf: pageResources)
                    }
                    if rawResources.count >= maxResourcesPerServer {
                        rawResources = Array(rawResources.prefix(maxResourcesPerServer))
                        break
                    }
                    if let next = resResult["nextCursor"] as? String, !next.isEmpty {
                        resCursor = next
                    } else {
                        break
                    }
                } catch LCMCPClientError.rpcError(let code, _) where code == -32601 {
                    break
                }
            }
        }

        let tools = buildToolSpecs(from: rawTools, server: server)
        let resources = buildResourceSpecs(from: rawResources, server: server)
        return LCMCPDiscoveryResult(
            sessionId: sessionId,
            tools: tools,
            resources: resources,
            serverInfoName: serverInfoName,
            serverInfoVersion: serverInfoVersion
        )
    }

    nonisolated static func callRPCMethod(
        server: LCMCPServerConfig,
        token: String?,
        sessionId: String?,
        requestID: Int,
        method: String,
        params: [String: LCJSONValue]
    ) async throws -> (SendableJSONDict, String?) {
        let url = try validatedServerURL(server)
        try validateAuthTokenPresence(server: server, token: token)
        let foundationParams = params.mapValues { $0.toFoundationObject() }

        let (result, updatedSession) = try await postStreamableRPC(
            url: url,
            server: server,
            token: token,
            sessionId: sessionId,
            requestID: requestID,
            method: method,
            params: foundationParams
        )
        return (SendableJSONDict(raw: result), updatedSession)
    }

    // MARK: - Streamable HTTP Low-Level JSON-RPC + SSE Parser

    private enum MCPHTTPResponsePayload: @unchecked Sendable {
        case buffered(Data, HTTPURLResponse)
        case sseMessage(SendableJSONDict, HTTPURLResponse)
    }

    private final class MCPStreamableHTTPDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let maxResponseBytes: Int
        private let expectedRequestID: Int?
        private let customHeaderName: String?

        private var buffer = Data()
        private var totalBytesReceived: Int = 0
        private var httpResponse: HTTPURLResponse?
        private var isStreamingSSE = false
        private var sseLineBuffer = Data()
        private var sseCurrentEventName: String?
        private var sseCurrentDataLines: [String] = []
        private var fallbackSSEResponse: SendableJSONDict?
        private var customError: Error?
        private var isCancelled = false
        private var activeTask: URLSessionDataTask?
        private var continuation: CheckedContinuation<MCPHTTPResponsePayload, Error>?

        init(maxResponseBytes: Int, expectedRequestID: Int?, customHeaderName: String?) {
            self.maxResponseBytes = maxResponseBytes
            self.expectedRequestID = expectedRequestID
            self.customHeaderName = customHeaderName
            super.init()
        }

        func start(task: URLSessionDataTask, continuation cont: CheckedContinuation<MCPHTTPResponsePayload, Error>) {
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
                    customError = LCMCPClientError.invalidEndpoint("Redirect target URL is missing.")
                }
                lock.unlock()
                completionHandler(nil)
                return
            }
            do {
                _ = try LCAgentWebTools.validateSafeExternalURL(targetURL.absoluteString)
            } catch {
                lock.lock()
                if customError == nil {
                    customError = LCMCPClientError.invalidEndpoint(
                        LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                    )
                }
                lock.unlock()
                completionHandler(nil)
                return
            }

            var sanitizedRequest = request
            if !Self.isSameOrigin(response.url, targetURL) {
                Self.stripSensitiveHeaders(from: &sanitizedRequest, customHeaderName: customHeaderName)
            }
            completionHandler(sanitizedRequest)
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
                customError = LCMCPClientError.invalidResponse("Non-HTTP response from MCP server.")
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if http.expectedContentLength > Int64(maxResponseBytes) {
                customError = LCMCPClientError.invalidResponse(
                    "MCP response exceeded \(maxResponseBytes) byte limit."
                )
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            httpResponse = http
            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            isStreamingSSE = (expectedRequestID != nil)
                && (200...299).contains(http.statusCode)
                && contentType.contains("text/event-stream")
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            var earlyCompletion: (CheckedContinuation<MCPHTTPResponsePayload, Error>, MCPHTTPResponsePayload)? = nil
            var shouldCancel = false

            lock.lock()
            if continuation == nil || customError != nil {
                lock.unlock()
                return
            }

            let nextTotal = totalBytesReceived + data.count
            if nextTotal > maxResponseBytes {
                customError = LCMCPClientError.invalidResponse(
                    "MCP response exceeded \(maxResponseBytes) byte limit."
                )
                shouldCancel = true
            } else {
                totalBytesReceived = nextTotal
                if isStreamingSSE, let expectedID = expectedRequestID {
                    if let matched = consumeSSEChunkLocked(data, expectedID: expectedID),
                       let cont = continuation,
                       let http = httpResponse {
                        continuation = nil
                        earlyCompletion = (cont, .sseMessage(matched, http))
                        shouldCancel = true
                    }
                } else {
                    buffer.append(data)
                }
            }
            lock.unlock()

            if shouldCancel {
                dataTask.cancel()
            }
            if let (cont, payload) = earlyCompletion {
                cont.resume(returning: payload)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let cont = continuation
            continuation = nil
            let capturedError = customError
            let capturedResponse = httpResponse
            let capturedData = buffer
            let capturedIsSSE = isStreamingSSE
            let capturedExpectedID = expectedRequestID

            var flushedSSE: SendableJSONDict? = nil
            if cont != nil, capturedError == nil, error == nil, capturedIsSSE, let expectedID = capturedExpectedID {
                flushedSSE = flushSSELocked(expectedID: expectedID) ?? fallbackSSEResponse
            }
            lock.unlock()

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
                cont.resume(throwing: LCMCPClientError.invalidResponse("No HTTP response received from MCP server."))
                return
            }
            if capturedIsSSE {
                if let flushedSSE {
                    cont.resume(returning: .sseMessage(flushedSSE, capturedResponse))
                } else {
                    cont.resume(throwing: LCMCPClientError.invalidResponse("SSE stream ended without a matching JSON-RPC response."))
                }
                return
            }
            cont.resume(returning: .buffered(capturedData, capturedResponse))
        }

        private func consumeSSEChunkLocked(_ data: Data, expectedID: Int) -> SendableJSONDict? {
            sseLineBuffer.append(data)
            var cursor = sseLineBuffer.startIndex
            let end = sseLineBuffer.endIndex
            while cursor < end, let newlineIdx = sseLineBuffer[cursor..<end].firstIndex(of: 0x0A) {
                var lineBytes = sseLineBuffer[cursor..<newlineIdx]
                cursor = sseLineBuffer.index(after: newlineIdx)
                if lineBytes.last == 0x0D {
                    lineBytes = lineBytes.dropLast()
                }
                let line = String(decoding: lineBytes, as: UTF8.self)
                if let matched = processSSELineLocked(line, expectedID: expectedID) {
                    sseLineBuffer.removeAll(keepingCapacity: false)
                    return matched
                }
            }
            if cursor > sseLineBuffer.startIndex {
                sseLineBuffer.removeSubrange(sseLineBuffer.startIndex..<cursor)
            }
            return nil
        }

        private func flushSSELocked(expectedID: Int) -> SendableJSONDict? {
            if !sseLineBuffer.isEmpty {
                var lineBytes = sseLineBuffer[...]
                sseLineBuffer.removeAll(keepingCapacity: false)
                if lineBytes.last == 0x0D {
                    lineBytes = lineBytes.dropLast()
                }
                let line = String(decoding: lineBytes, as: UTF8.self)
                if let matched = processSSELineLocked(line, expectedID: expectedID) {
                    return matched
                }
            }
            return dispatchPendingSSEEventLocked(expectedID: expectedID)
        }

        private func processSSELineLocked(_ line: String, expectedID: Int) -> SendableJSONDict? {
            if line.isEmpty {
                return dispatchPendingSSEEventLocked(expectedID: expectedID)
            }
            if line.hasPrefix(":") {
                return nil
            }
            if line.hasPrefix("event:") {
                var value = String(line.dropFirst(6))
                if value.hasPrefix(" ") {
                    value.removeFirst()
                }
                sseCurrentEventName = value.trimmingCharacters(in: .whitespaces)
                return nil
            }
            if line.hasPrefix("data:") {
                var value = String(line.dropFirst(5))
                if value.hasPrefix(" ") {
                    value.removeFirst()
                }
                sseCurrentDataLines.append(value)
                return nil
            }
            return nil
        }

        private func dispatchPendingSSEEventLocked(expectedID: Int) -> SendableJSONDict? {
            guard !sseCurrentDataLines.isEmpty else {
                sseCurrentEventName = nil
                return nil
            }
            let eventName = sseCurrentEventName
            let payloadText = sseCurrentDataLines.joined(separator: "\n")
            sseCurrentDataLines.removeAll(keepingCapacity: true)
            sseCurrentEventName = nil

            if let eventName, !eventName.isEmpty, eventName != "message" {
                return nil
            }

            let trimmed = payloadText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "[DONE]",
                  let payloadData = trimmed.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: payloadData, options: []) else {
                return nil
            }

            let candidates: [[String: Any]]
            if let obj = parsed as? [String: Any] {
                candidates = [obj]
            } else if let arr = parsed as? [[String: Any]] {
                candidates = arr
            } else {
                return nil
            }

            for candidate in candidates {
                if LCMCPClientManager.jsonRPCIDMatches(candidate["id"], expected: expectedID) {
                    return SendableJSONDict(raw: candidate)
                }
                if candidate["result"] != nil || candidate["error"] != nil {
                    fallbackSSEResponse = SendableJSONDict(raw: candidate)
                }
            }
            return nil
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

        private static func stripSensitiveHeaders(from request: inout URLRequest, customHeaderName: String?) {
            var lowerNames: Set<String> = ["authorization", "cookie"]
            let trimmedCustom = customHeaderName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmedCustom, !trimmedCustom.isEmpty {
                lowerNames.insert(trimmedCustom.lowercased())
            }
            if let existing = request.allHTTPHeaderFields {
                for key in existing.keys where lowerNames.contains(key.lowercased()) {
                    request.setValue(nil, forHTTPHeaderField: key)
                }
            }
            request.setValue(nil, forHTTPHeaderField: "Authorization")
            request.setValue(nil, forHTTPHeaderField: "Cookie")
            if let trimmedCustom, !trimmedCustom.isEmpty {
                request.setValue(nil, forHTTPHeaderField: trimmedCustom)
            }
        }
    }

    private nonisolated static func performStreamableHTTPRequest(
        request: URLRequest,
        timeout: TimeInterval,
        maxResponseBytes: Int,
        expectedRequestID: Int?,
        customHeaderName: String?
    ) async throws -> MCPHTTPResponsePayload {
        let delegate = MCPStreamableHTTPDelegate(
            maxResponseBytes: maxResponseBytes,
            expectedRequestID: expectedRequestID,
            customHeaderName: customHeaderName
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout, 60)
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

    private nonisolated static func effectiveCustomHeaderName(for server: LCMCPServerConfig) -> String? {
        if server.authMode == .customHeader {
            return LCAgentKeychain.sanitizeHeaderName(server.customHeaderName, fallback: "X-API-Key")
        }
        let cleaned = server.customHeaderName.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private nonisolated static func postStreamableRPC(
        url: URL,
        server: LCMCPServerConfig,
        token: String?,
        sessionId: String?,
        requestID: Int,
        method: String,
        params: [String: Any]?
    ) async throws -> ([String: Any], String?) {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": requestID,
            "method": method
        ]
        if let params {
            payload["params"] = params
        }
        let bodyData = try JSONSerialization.data(withJSONObject: payload, options: [])

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let sessionId, !sessionId.isEmpty {
            request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        }
        applyAuthHeaders(to: &request, server: server, token: token)

        let payloadResult = try await performStreamableHTTPRequest(
            request: request,
            timeout: 45,
            maxResponseBytes: maxResponseBytes,
            expectedRequestID: requestID,
            customHeaderName: effectiveCustomHeaderName(for: server)
        )

        let http: HTTPURLResponse
        let rpcMessage: [String: Any]

        switch payloadResult {
        case .sseMessage(let msgBox, let response):
            http = response
            rpcMessage = msgBox.raw
        case .buffered(let data, let response):
            http = response

            if http.statusCode == 404 && sessionId != nil {
                throw LCMCPClientError.sessionExpired
            }

            guard (200...299).contains(http.statusCode) else {
                let preview = String(data: data.prefix(400), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if http.statusCode == 405 {
                    throw LCMCPClientError.httpError(
                        405,
                        "Method Not Allowed on POST. Verify the server implements MCP Streamable HTTP (2025-06-18) on this endpoint."
                    )
                }
                throw LCMCPClientError.httpError(http.statusCode, scrubErrorMessage(preview, token: token))
            }

            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if contentType.contains("text/event-stream") {
                rpcMessage = try parseSSEJSONRPCMessage(data: data, expectedID: requestID)
            } else {
                rpcMessage = try parseJSONRPCBody(data: data, expectedID: requestID)
            }
        }

        let returnedSessionId = extractSessionId(from: http) ?? sessionId
        let resultObj = try extractJSONRPCResult(from: rpcMessage)
        return (resultObj, returnedSessionId)
    }

    private nonisolated static func postStreamableNotification(
        url: URL,
        server: LCMCPServerConfig,
        token: String?,
        sessionId: String?,
        method: String,
        params: [String: Any]?
    ) async throws {
        var payload: [String: Any] = [
            "jsonrpc": "2.0",
            "method": method
        ]
        if let params {
            payload["params"] = params
        }
        let bodyData = try JSONSerialization.data(withJSONObject: payload, options: [])

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpBody = bodyData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let sessionId, !sessionId.isEmpty {
            request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        }
        applyAuthHeaders(to: &request, server: server, token: token)

        _ = try await performStreamableHTTPRequest(
            request: request,
            timeout: 20,
            maxResponseBytes: maxControlResponseBytes,
            expectedRequestID: nil,
            customHeaderName: effectiveCustomHeaderName(for: server)
        )
    }

    nonisolated static func sendBestEffortSessionDelete(
        server: LCMCPServerConfig,
        sessionId: String,
        token: String?
    ) async {
        guard let url = try? validatedServerURL(server) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 10
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(sessionId, forHTTPHeaderField: "Mcp-Session-Id")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        applyAuthHeaders(to: &request, server: server, token: token)

        _ = try? await performStreamableHTTPRequest(
            request: request,
            timeout: 10,
            maxResponseBytes: maxControlResponseBytes,
            expectedRequestID: nil,
            customHeaderName: effectiveCustomHeaderName(for: server)
        )
    }
}
