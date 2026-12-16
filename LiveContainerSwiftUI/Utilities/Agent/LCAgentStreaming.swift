//
//  LCAgentStreaming.swift
//  LiveContainerSwiftUI
//
//  Incremental SSE parser, partial JSON live-write scanner, retrying HTTP backend,
//  and multi-provider LLM streaming client (Anthropic, OpenAI-compatible, Gemini, Apple FoundationModels).
//

import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Incremental Server-Sent Events Parser

struct LCSSEParser: Sendable {
    private var byteBuffer: [UInt8] = []
    private var bomCandidate: [UInt8] = []
    private var checkedBOM = false
    private var pendingCarriageReturn = false
    private var currentEvent: String?
    private var dataLines: [String] = []

    init() {}

    mutating func feed(_ data: Data) -> [(event: String?, data: String)] {
        guard !data.isEmpty else { return [] }
        var emitted: [(event: String?, data: String)] = []

        for byte in data {
            if !checkedBOM {
                if handleBOMByte(byte, emitted: &emitted) {
                    continue
                }
            }
            processByte(byte, emitted: &emitted)
        }

        return emitted
    }

    mutating func feed(_ text: String) -> [(event: String?, data: String)] {
        feed(Data(text.utf8))
    }

    mutating func finish() -> [(event: String?, data: String)] {
        var emitted: [(event: String?, data: String)] = []

        if !checkedBOM && !bomCandidate.isEmpty {
            checkedBOM = true
            let pending = bomCandidate
            bomCandidate.removeAll(keepingCapacity: false)
            for byte in pending {
                processByte(byte, emitted: &emitted)
            }
        }

        pendingCarriageReturn = false

        if !byteBuffer.isEmpty {
            let line = String(decoding: byteBuffer, as: UTF8.self)
            byteBuffer.removeAll(keepingCapacity: false)
            processLine(line, emitted: &emitted)
        }

        if !dataLines.isEmpty {
            emitted.append((event: currentEvent, data: dataLines.joined(separator: "\n")))
            currentEvent = nil
            dataLines.removeAll(keepingCapacity: false)
        } else {
            currentEvent = nil
        }

        return emitted
    }

    // MARK: Private Helpers

    /// Returns `true` if `byte` was consumed by BOM detection.
    private mutating func handleBOMByte(_ byte: UInt8, emitted: inout [(event: String?, data: String)]) -> Bool {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let expected = bom[bomCandidate.count]
        if byte == expected {
            bomCandidate.append(byte)
            if bomCandidate.count == bom.count {
                bomCandidate.removeAll(keepingCapacity: false)
                checkedBOM = true
            }
            return true
        }

        checkedBOM = true
        if !bomCandidate.isEmpty {
            let buffered = bomCandidate
            bomCandidate.removeAll(keepingCapacity: false)
            for prevByte in buffered {
                processByte(prevByte, emitted: &emitted)
            }
        }
        return false
    }

    private mutating func processByte(_ byte: UInt8, emitted: inout [(event: String?, data: String)]) {
        if pendingCarriageReturn {
            pendingCarriageReturn = false
            if byte == 0x0A { // Paired LF of CRLF
                return
            }
        }

        if byte == 0x0D { // CR
            let line = String(decoding: byteBuffer, as: UTF8.self)
            byteBuffer.removeAll(keepingCapacity: true)
            processLine(line, emitted: &emitted)
            pendingCarriageReturn = true
        } else if byte == 0x0A { // LF
            let line = String(decoding: byteBuffer, as: UTF8.self)
            byteBuffer.removeAll(keepingCapacity: true)
            processLine(line, emitted: &emitted)
        } else {
            byteBuffer.append(byte)
        }
    }

    private mutating func processLine(_ line: String, emitted: inout [(event: String?, data: String)]) {
        // Empty line dispatches the accumulated event.
        if line.isEmpty {
            if !dataLines.isEmpty {
                emitted.append((event: currentEvent, data: dataLines.joined(separator: "\n")))
                dataLines.removeAll(keepingCapacity: true)
            }
            currentEvent = nil
            return
        }

        // Comment line per SSE specification.
        if line.first == ":" {
            return
        }

        let field: String
        let value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            let afterColon = line.index(after: colonIndex)
            if afterColon < line.endIndex, line[afterColon] == " " {
                value = String(line[line.index(after: afterColon)...])
            } else {
                value = String(line[afterColon...])
            }
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            currentEvent = value.isEmpty ? nil : value
        case "data":
            dataLines.append(value)
        default:
            break
        }
    }
}

// MARK: - Partial Tool Input Live Write Preview Scanner

struct LCPartialToolInputScanner: Sendable {
    private(set) var toolName: String
    private(set) var accumulatedJSON: String = ""
    let maxTailLines: Int

    init(toolName: String = "", maxTailLines: Int = 8) {
        self.toolName = toolName
        self.maxTailLines = max(1, maxTailLines)
    }

    mutating func reset(toolName: String = "") {
        self.toolName = toolName
        self.accumulatedJSON = ""
    }

    mutating func append(_ partialJSON: String) -> LCAgentLiveWritePreview? {
        accumulatedJSON.append(partialJSON)
        return Self.scan(toolName: toolName, partialJSON: accumulatedJSON, maxTailLines: maxTailLines)
    }

    var currentPreview: LCAgentLiveWritePreview? {
        Self.scan(toolName: toolName, partialJSON: accumulatedJSON, maxTailLines: maxTailLines)
    }

    static func scan(
        toolName: String,
        partialJSON: String,
        maxTailLines: Int = 8
    ) -> LCAgentLiveWritePreview? {
        guard isWriteTool(toolName), !partialJSON.isEmpty else {
            return nil
        }

        let fields = extractPartialTopLevelStrings(from: partialJSON)
        let filePath = fields["path"]
            ?? fields["file_path"]
            ?? fields["relative_path"]
            ?? ""
        let content = fields["content"]
            ?? fields["new_text"]
            ?? fields["new_string"]
            ?? fields["replacement"]

        if filePath.isEmpty && (content == nil || content?.isEmpty == true) {
            return nil
        }

        let body = content ?? ""
        let byteCount = body.utf8.count
        let (lineCount, tailLines) = summarizeLines(body, maxTailLines: max(1, maxTailLines))

        return LCAgentLiveWritePreview(
            toolName: toolName,
            filePath: filePath,
            lineCount: lineCount,
            byteCount: byteCount,
            tailLines: tailLines
        )
    }

    // MARK: Private JSON Partial Scanner

    private static func isWriteTool(_ name: String) -> Bool {
        let lower = name.lowercased()
        switch lower {
        case "write_file", "edit_file", "create_file", "patch_file", "replace_in_file",
             "studio_write_file", "studio_edit_file":
            return true
        default:
            return lower.contains("write_file") || lower.contains("edit_file")
        }
    }

    private static func summarizeLines(_ text: String, maxTailLines: Int) -> (lineCount: Int, tailLines: String) {
        guard !text.isEmpty else {
            return (0, "")
        }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > 1 && lines.last == "" {
            lines.removeLast()
        }
        let count = lines.count
        let tail = lines.suffix(maxTailLines).joined(separator: "\n")
        return (count, tail)
    }

    /// Resiliently scans top-level `"key": "string"` pairs from a complete or truncated JSON object.
    private static func extractPartialTopLevelStrings(from json: String) -> [String: String] {
        var result: [String: String] = [:]
        let scalars = json.unicodeScalars
        var index = scalars.startIndex
        let end = scalars.endIndex

        func skipWhitespace() {
            while index < end {
                let s = scalars[index]
                if s == " " || s == "\t" || s == "\n" || s == "\r" {
                    index = scalars.index(after: index)
                } else {
                    break
                }
            }
        }

        func readHex4(from start: String.UnicodeScalarView.Index) -> (UInt32, String.UnicodeScalarView.Index)? {
            var cursor = start
            var value: UInt32 = 0
            for _ in 0..<4 {
                guard cursor < end else { return nil }
                let digit = scalars[cursor].value
                let nibble: UInt32
                switch digit {
                case 48...57: nibble = digit - 48
                case 65...70: nibble = digit - 55
                case 97...102: nibble = digit - 87
                default: return nil
                }
                value = (value << 4) | nibble
                cursor = scalars.index(after: cursor)
            }
            return (value, cursor)
        }

        /// Parses a JSON string starting at the opening `"`.
        /// Returns `(decodedValue, wasClosed)`.
        func parseJSONString() -> (String, Bool)? {
            guard index < end, scalars[index] == "\"" else { return nil }
            index = scalars.index(after: index)

            var decoded = ""
            decoded.reserveCapacity(64)

            while index < end {
                let scalar = scalars[index]
                index = scalars.index(after: index)

                if scalar == "\"" {
                    return (decoded, true)
                }
                if scalar == "\\" {
                    guard index < end else {
                        // Truncated right after backslash
                        return (decoded, false)
                    }
                    let escaped = scalars[index]
                    index = scalars.index(after: index)
                    switch escaped {
                    case "\"": decoded.append("\"")
                    case "\\": decoded.append("\\")
                    case "/": decoded.append("/")
                    case "b": decoded.append("\u{0008}")
                    case "f": decoded.append("\u{000C}")
                    case "n": decoded.append("\n")
                    case "r": decoded.append("\r")
                    case "t": decoded.append("\t")
                    case "u":
                        guard let (codeUnit, afterHex) = readHex4(from: index) else {
                            // Incomplete \uXXXX at end of partial chunk
                            return (decoded, false)
                        }
                        index = afterHex
                        if (0xD800...0xDBFF).contains(codeUnit) {
                            // High surrogate; check for trailing \uXXXX low surrogate
                            let saved = index
                            if index < end, scalars[index] == "\\" {
                                let afterSlash = scalars.index(after: index)
                                if afterSlash < end, scalars[afterSlash] == "u" {
                                    let lowStart = scalars.index(after: afterSlash)
                                    if let (lowUnit, afterLow) = readHex4(from: lowStart),
                                       (0xDC00...0xDFFF).contains(lowUnit) {
                                        index = afterLow
                                        let combined = 0x10000 + ((codeUnit - 0xD800) << 10) + (lowUnit - 0xDC00)
                                        if let unicodeScalar = UnicodeScalar(combined) {
                                            decoded.unicodeScalars.append(unicodeScalar)
                                        }
                                        continue
                                    } else if lowStart == end || scalars.distance(from: lowStart, to: end) < 4 {
                                        // Incomplete low surrogate at end of partial chunk
                                        index = saved
                                        return (decoded, false)
                                    }
                                } else if afterSlash == end {
                                    index = saved
                                    return (decoded, false)
                                }
                            } else if index == end {
                                return (decoded, false)
                            }
                            decoded.append("\u{FFFD}")
                        } else if let unicodeScalar = UnicodeScalar(codeUnit) {
                            decoded.unicodeScalars.append(unicodeScalar)
                        }
                    default:
                        decoded.unicodeScalars.append(escaped)
                    }
                } else {
                    decoded.unicodeScalars.append(scalar)
                }
            }

            return (decoded, false)
        }

        func skipNonStringValue() -> Bool {
            guard index < end else { return false }
            let startScalar = scalars[index]
            if startScalar == "{" || startScalar == "[" {
                var depth = 0
                var inString = false
                var escaped = false
                while index < end {
                    let s = scalars[index]
                    index = scalars.index(after: index)
                    if inString {
                        if escaped {
                            escaped = false
                        } else if s == "\\" {
                            escaped = true
                        } else if s == "\"" {
                            inString = false
                        }
                    } else {
                        if s == "\"" {
                            inString = true
                        } else if s == "{" || s == "[" {
                            depth += 1
                        } else if s == "}" || s == "]" {
                            depth -= 1
                            if depth == 0 {
                                return true
                            }
                        }
                    }
                }
                return false
            }

            // Primitive: number, boolean, null
            while index < end {
                let s = scalars[index]
                if s == "," || s == "}" || s == " " || s == "\t" || s == "\n" || s == "\r" {
                    return true
                }
                index = scalars.index(after: index)
            }
            return false
        }

        skipWhitespace()
        guard index < end, scalars[index] == "{" else {
            return result
        }
        index = scalars.index(after: index)

        while index < end {
            skipWhitespace()
            guard index < end else { break }
            if scalars[index] == "}" {
                break
            }
            if scalars[index] == "," {
                index = scalars.index(after: index)
                continue
            }

            guard let (key, keyClosed) = parseJSONString(), keyClosed else {
                break
            }

            skipWhitespace()
            guard index < end, scalars[index] == ":" else {
                break
            }
            index = scalars.index(after: index)
            skipWhitespace()
            guard index < end else {
                break
            }

            if scalars[index] == "\"" {
                if let (value, valueClosed) = parseJSONString() {
                    result[key] = value
                    if !valueClosed {
                        break
                    }
                } else {
                    break
                }
            } else {
                if !skipNonStringValue() {
                    break
                }
            }
        }

        return result
    }
}

// MARK: - Multi-Provider LLM Client

enum LCAgentLLMClient {
    static func streamTurn(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition]
    ) -> AsyncThrowingStream<LCAgentStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await executeStreamTurn(
                        config: config,
                        systemPrompt: systemPrompt,
                        messages: messages,
                        tools: tools,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: LCAgentError.cancelled)
                } catch let error as LCAgentError {
                    continuation.finish(throwing: error)
                } catch let error as URLError where error.code == .cancelled {
                    continuation.finish(throwing: LCAgentError.cancelled)
                } catch {
                    continuation.finish(
                        throwing: LCAgentError.networkError(
                            LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                        )
                    )
                }
            }

            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    static func fetchAvailableModels(config: LCAgentProviderConfig) async throws -> [LCAgentModelOption] {
        let provider = config.activeProvider
        if config.activeWireFormat == .appleOnDevice || provider == .appleFoundationModels {
            return LCAgentProviderKind.appleFoundationModels.fallbackModels
        }

        let apiKey = resolveAPIKey(for: provider)
        if provider.requiresAPIKey && (apiKey == nil || apiKey?.isEmpty == true) {
            return provider.fallbackModels
        }

        do {
            let models = try await fetchModelsStrict(config: config)
            return models.isEmpty ? provider.fallbackModels : models
        } catch is CancellationError {
            throw LCAgentError.cancelled
        } catch LCAgentError.cancelled {
            throw LCAgentError.cancelled
        } catch let error as LCAgentError {
            if case .invalidEndpointURL = error {
                throw error
            }
            return provider.fallbackModels
        } catch {
            return provider.fallbackModels
        }
    }

    static func testConnection(config: LCAgentProviderConfig) async throws -> String {
        let provider = config.activeProvider
        let wireFormat = config.activeWireFormat

        if wireFormat == .appleOnDevice || provider == .appleFoundationModels {
            #if canImport(FoundationModels)
            if #available(iOS 26.0, macOS 26.0, *) {
                let model = SystemLanguageModel.default
                switch model.availability {
                case .available:
                    return "Apple On-Device Foundation Models ready."
                case .unavailable(let reason):
                    throw LCAgentError.appleOnDeviceUnavailable(appleUnavailableDescription(for: reason))
                }
            }
            #endif
            throw LCAgentError.appleOnDeviceUnavailable("Apple FoundationModels is unavailable on this OS.")
        }

        do {
            let models = try await fetchModelsStrict(config: config)
            if models.isEmpty {
                return "Connected to \(provider.displayName)."
            }
            return "Connected to \(provider.displayName) (\(models.count) models available)."
        } catch let error as LCAgentError {
            // Some minimal custom proxies do not expose /models; try a tiny 1-token chat probe.
            if provider == .custom, case .httpError(let code, _) = error, code == 404 {
                return try await probeCustomEndpointWithMinimalTurn(config: config)
            }
            throw error
        }
    }

    // MARK: - Stream Dispatch

    private static func executeStreamTurn(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()

        switch config.activeWireFormat {
        case .claudeMessages:
            try await streamClaudeMessages(
                config: config,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                continuation: continuation
            )
        case .openAIChat:
            try await streamOpenAIChat(
                config: config,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                continuation: continuation
            )
        case .geminiNative:
            try await streamGeminiNative(
                config: config,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                continuation: continuation
            )
        case .appleOnDevice:
            try await streamAppleFoundationModels(
                config: config,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                continuation: continuation
            )
        }
    }

    // MARK: - 1. Anthropic Claude Messages

    private static func streamClaudeMessages(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation
    ) async throws {
        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let apiKey = try requireAPIKeyIfNeeded(for: config.activeProvider)
        let endpoint = resolveClaudeMessagesURL(baseURL: baseURL)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if let apiKey, !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        }

        let modelID = config.selectedModelID
        let thinkingPayload = claudeThinkingPayload(modelID: modelID, enableThinking: config.enableThinking)

        var body: [String: Any] = [
            "model": modelID,
            "max_tokens": thinkingPayload != nil ? 16_384 : 8_192,
            "stream": true
        ]

        if let thinkingPayload {
            body["thinking"] = thinkingPayload
        }

        if !systemPrompt.isEmpty {
            body["system"] = [
                [
                    "type": "text",
                    "text": systemPrompt,
                    "cache_control": ["type": "ephemeral"]
                ]
            ]
        }

        if !tools.isEmpty {
            var mappedTools: [[String: Any]] = tools.map { tool in
                [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": tool.inputSchema.mapValues { $0.toFoundationObject() }
                ]
            }
            if !mappedTools.isEmpty {
                mappedTools[mappedTools.count - 1]["cache_control"] = ["type": "ephemeral"]
            }
            body["tools"] = mappedTools
        }

        body["messages"] = buildClaudeMessages(messages)
        request.httpBody = try serializeJSON(body)

        let (bytes, _) = try await RetryingBackend.bytes(for: request)

        enum ActiveClaudeBlock {
            case text(String)
            case thinking(String)
            case toolUse(id: String, name: String, json: String)
        }

        var blocksByIndex: [Int: ActiveClaudeBlock] = [:]
        var usage = LCAgentTokenUsage()
        var stopReason = "end_turn"
        var didEmitCompleted = false

        func finalizeTurn() {
            guard !didEmitCompleted else { return }
            didEmitCompleted = true
            let orderedBlocks: [LCAgentContentBlock] = blocksByIndex.keys.sorted().compactMap { index in
                guard let block = blocksByIndex[index] else { return nil }
                switch block {
                case .text(let text):
                    return text.isEmpty ? nil : .text(text)
                case .thinking(let thought):
                    return thought.isEmpty ? nil : .thinking(thought)
                case .toolUse(let id, let name, let json):
                    let normalized = json.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .toolUse(LCAgentToolCall(id: id, name: name, inputJSON: normalized.isEmpty ? "{}" : normalized))
                }
            }
            continuation.yield(.completedTurn(blocks: orderedBlocks, usage: usage, stopReason: stopReason))
        }

        try await streamSSEEvents(from: bytes) { eventName, data in
            guard !data.isEmpty, data != "[DONE]" else { return }
            guard let json = parseJSONObject(data) else { return }

            let eventType = (json["type"] as? String) ?? eventName ?? ""
            switch eventType {
            case "message_start":
                if let message = json["message"] as? [String: Any],
                   let rawUsage = message["usage"] as? [String: Any] {
                    if let input = rawUsage["input_tokens"] as? Int {
                        usage.inputTokens = input
                    }
                    let cacheRead = (rawUsage["cache_read_input_tokens"] as? Int) ?? 0
                    let cacheCreate = (rawUsage["cache_creation_input_tokens"] as? Int) ?? 0
                    usage.cachedTokens = cacheRead + cacheCreate
                    if let output = rawUsage["output_tokens"] as? Int {
                        usage.outputTokens = output
                    }
                }

            case "content_block_start":
                let index = (json["index"] as? Int) ?? blocksByIndex.count
                guard let contentBlock = json["content_block"] as? [String: Any],
                      let blockType = contentBlock["type"] as? String else {
                    return
                }
                switch blockType {
                case "text":
                    let initial = (contentBlock["text"] as? String) ?? ""
                    blocksByIndex[index] = .text(initial)
                    if !initial.isEmpty {
                        continuation.yield(.textDelta(initial))
                    }
                case "thinking":
                    let initial = (contentBlock["thinking"] as? String) ?? ""
                    blocksByIndex[index] = .thinking(initial)
                    if !initial.isEmpty {
                        continuation.yield(.thinkingDelta(initial))
                    }
                case "tool_use":
                    let id = (contentBlock["id"] as? String) ?? "toolu_\(UUID().uuidString.prefix(12))"
                    let name = (contentBlock["name"] as? String) ?? "unknown_tool"
                    blocksByIndex[index] = .toolUse(id: id, name: name, json: "")
                    continuation.yield(.toolInputDelta(id: id, name: name, partialJSON: ""))
                default:
                    break
                }

            case "content_block_delta":
                let index = (json["index"] as? Int) ?? max(0, blocksByIndex.count - 1)
                guard let delta = json["delta"] as? [String: Any],
                      let deltaType = delta["type"] as? String else {
                    return
                }
                switch deltaType {
                case "text_delta":
                    if let text = delta["text"] as? String, !text.isEmpty {
                        if case .text(let existing) = blocksByIndex[index] {
                            blocksByIndex[index] = .text(existing + text)
                        } else {
                            blocksByIndex[index] = .text(text)
                        }
                        continuation.yield(.textDelta(text))
                    }
                case "thinking_delta":
                    if let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                        if case .thinking(let existing) = blocksByIndex[index] {
                            blocksByIndex[index] = .thinking(existing + thinking)
                        } else {
                            blocksByIndex[index] = .thinking(thinking)
                        }
                        continuation.yield(.thinkingDelta(thinking))
                    }
                case "input_json_delta":
                    if let partial = delta["partial_json"] as? String {
                        if case .toolUse(let id, let name, let existing) = blocksByIndex[index] {
                            blocksByIndex[index] = .toolUse(id: id, name: name, json: existing + partial)
                            if !partial.isEmpty {
                                continuation.yield(.toolInputDelta(id: id, name: name, partialJSON: partial))
                            }
                        }
                    }
                default:
                    break
                }

            case "message_delta":
                if let delta = json["delta"] as? [String: Any],
                   let reason = delta["stop_reason"] as? String, !reason.isEmpty {
                    stopReason = reason
                }
                if let rawUsage = json["usage"] as? [String: Any] {
                    if let output = rawUsage["output_tokens"] as? Int {
                        usage.outputTokens = output
                    }
                    if let input = rawUsage["input_tokens"] as? Int {
                        usage.inputTokens = input
                    }
                    if let cacheRead = rawUsage["cache_read_input_tokens"] as? Int {
                        usage.cachedTokens = max(usage.cachedTokens, cacheRead)
                    }
                }

            case "message_stop":
                finalizeTurn()

            case "error":
                let errorDict = json["error"] as? [String: Any]
                let rawMessage = (errorDict?["message"] as? String) ?? data
                throw classifyProviderError(statusCode: 500, rawBody: rawMessage)

            default:
                break
            }
        }

        finalizeTurn()
    }

    private static func claudeThinkingPayload(modelID: String, enableThinking: Bool) -> [String: Any]? {
        guard enableThinking else { return nil }
        let lower = modelID.lowercased()
        if lower.contains("claude-3-haiku")
            || lower.contains("claude-3-5-haiku")
            || lower.contains("claude-3-5-sonnet")
            || lower.contains("claude-3-opus")
            || lower.contains("claude-3-sonnet") {
            return nil
        }
        // Claude 4.6+ supports adaptive thinking; Claude 3.7 / 4.0 / 4.5 use budgeted extended thinking.
        if lower.contains("4-6") || lower.contains("4.6") {
            return ["type": "adaptive"]
        }
        if lower.contains("3-7") || lower.contains("4-5") || lower.contains("4-1") || lower.contains("4-0") || lower.contains("claude-sonnet-4") || lower.contains("claude-opus-4") || lower.contains("claude-haiku-4") {
            return ["type": "enabled", "budget_tokens": 4_096]
        }
        return ["type": "adaptive"]
    }

    private static func buildClaudeMessages(_ messages: [LCAgentMessage]) -> [[String: Any]] {
        var result: [[String: Any]] = []

        func appendContent(role: String, blocks: [[String: Any]]) {
            guard !blocks.isEmpty else { return }
            if var last = result.last,
               let lastRole = last["role"] as? String,
               lastRole == role,
               var existingBlocks = last["content"] as? [[String: Any]] {
                existingBlocks.append(contentsOf: blocks)
                last["content"] = existingBlocks
                result[result.count - 1] = last
            } else {
                result.append([
                    "role": role,
                    "content": blocks
                ])
            }
        }

        for message in messages {
            let mappedRole: String = (message.role == .assistant) ? "assistant" : "user"
            var mappedBlocks: [[String: Any]] = []

            for block in message.blocks {
                switch block {
                case .text(let text):
                    if !text.isEmpty {
                        mappedBlocks.append(["type": "text", "text": text])
                    }
                case .thinking:
                    // Omit unsigned thinking blocks in outbound history (Anthropic requires verified signatures).
                    break
                case .toolUse(let call):
                    let inputObject = parseJSONObject(call.inputJSON) ?? [:]
                    mappedBlocks.append([
                        "type": "tool_use",
                        "id": call.id,
                        "name": call.name,
                        "input": inputObject
                    ])
                case .toolResult(let payload):
                    if let imageBase64 = payload.imageBase64, !imageBase64.isEmpty {
                        var contentParts: [[String: Any]] = []
                        if !payload.content.isEmpty {
                            contentParts.append(["type": "text", "text": payload.content])
                        }
                        contentParts.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": "image/png",
                                "data": imageBase64
                            ]
                        ])
                        mappedBlocks.append([
                            "type": "tool_result",
                            "tool_use_id": payload.toolUseId,
                            "is_error": payload.isError,
                            "content": contentParts
                        ])
                    } else {
                        mappedBlocks.append([
                            "type": "tool_result",
                            "tool_use_id": payload.toolUseId,
                            "is_error": payload.isError,
                            "content": payload.content
                        ])
                    }
                }
            }

            appendContent(role: mappedRole, blocks: mappedBlocks)
        }

        // Attach ephemeral cache_control breakpoint on the latest user turn for multi-turn caching.
        if let lastUserIdx = result.lastIndex(where: { ($0["role"] as? String) == "user" }),
           var blocks = result[lastUserIdx]["content"] as? [[String: Any]],
           !blocks.isEmpty {
            blocks[blocks.count - 1]["cache_control"] = ["type": "ephemeral"]
            result[lastUserIdx]["content"] = blocks
        }

        return result
    }

    // MARK: - 2. OpenAI Chat Completions (OpenAI, OpenRouter, DeepSeek, Custom)

    private static func streamOpenAIChat(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation
    ) async throws {
        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let apiKey = try requireAPIKeyIfNeeded(for: config.activeProvider)
        let endpoint = resolveOpenAIChatURL(baseURL: baseURL)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if config.activeProvider == .openRouter {
            request.setValue("https://livecontainer.app", forHTTPHeaderField: "HTTP-Referer")
            request.setValue("LiveContainer Studio", forHTTPHeaderField: "X-Title")
        }

        var body: [String: Any] = [
            "model": config.selectedModelID,
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": buildOpenAIMessages(systemPrompt: systemPrompt, messages: messages)
        ]

        if !tools.isEmpty {
            body["tools"] = tools.map { tool -> [String: Any] in
                [
                    "type": "function",
                    "function": [
                        "name": tool.name,
                        "description": tool.description,
                        "parameters": tool.inputSchema.mapValues { $0.toFoundationObject() }
                    ]
                ]
            }
        }

        request.httpBody = try serializeJSON(body)

        let (bytes, _) = try await RetryingBackend.bytes(for: request)

        struct PendingOpenAIToolCall {
            var id: String
            var name: String
            var arguments: String
            var announced: Bool
        }

        var textBuffer = ""
        var thinkingBuffer = ""
        var toolCallsByIndex: [Int: PendingOpenAIToolCall] = [:]
        var usage = LCAgentTokenUsage()
        var stopReason = "stop"
        var didEmitCompleted = false

        func finalizeTurn() {
            guard !didEmitCompleted else { return }
            didEmitCompleted = true
            var blocks: [LCAgentContentBlock] = []
            if !thinkingBuffer.isEmpty {
                blocks.append(.thinking(thinkingBuffer))
            }
            if !textBuffer.isEmpty {
                blocks.append(.text(textBuffer))
            }
            for index in toolCallsByIndex.keys.sorted() {
                if let call = toolCallsByIndex[index] {
                    let trimmedArgs = call.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
                    blocks.append(
                        .toolUse(
                            LCAgentToolCall(
                                id: call.id,
                                name: call.name,
                                inputJSON: trimmedArgs.isEmpty ? "{}" : trimmedArgs
                            )
                        )
                    )
                }
            }
            continuation.yield(.completedTurn(blocks: blocks, usage: usage, stopReason: stopReason))
        }

        try await streamSSEEvents(from: bytes) { _, data in
            guard !data.isEmpty else { return }
            if data == "[DONE]" {
                finalizeTurn()
                return
            }

            guard let json = parseJSONObject(data) else { return }

            if let errorDict = json["error"] as? [String: Any] {
                let message = (errorDict["message"] as? String) ?? data
                throw classifyProviderError(statusCode: 500, rawBody: message)
            }

            if let rawUsage = json["usage"] as? [String: Any] {
                if let promptTokens = rawUsage["prompt_tokens"] as? Int {
                    usage.inputTokens = promptTokens
                }
                if let completionTokens = rawUsage["completion_tokens"] as? Int {
                    usage.outputTokens = completionTokens
                }
                if let details = rawUsage["prompt_tokens_details"] as? [String: Any],
                   let cached = details["cached_tokens"] as? Int {
                    usage.cachedTokens = cached
                } else if let cacheHit = rawUsage["prompt_cache_hit_tokens"] as? Int {
                    usage.cachedTokens = cacheHit
                }
            }

            guard let choices = json["choices"] as? [[String: Any]],
                  let choice = choices.first else {
                return
            }

            if let finishReason = choice["finish_reason"] as? String, !finishReason.isEmpty {
                stopReason = finishReason
            }

            guard let delta = choice["delta"] as? [String: Any] else { return }

            if let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String),
               !reasoning.isEmpty {
                thinkingBuffer.append(reasoning)
                continuation.yield(.thinkingDelta(reasoning))
            }

            if let content = delta["content"] as? String, !content.isEmpty {
                textBuffer.append(content)
                continuation.yield(.textDelta(content))
            }

            if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                for rawCall in toolCalls {
                    let index = (rawCall["index"] as? Int) ?? 0
                    var pending = toolCallsByIndex[index] ?? PendingOpenAIToolCall(
                        id: "call_\(index)_\(UUID().uuidString.prefix(8))",
                        name: "",
                        arguments: "",
                        announced: false
                    )

                    if let id = rawCall["id"] as? String, !id.isEmpty {
                        pending.id = id
                    }

                    var argDelta = ""
                    if let function = rawCall["function"] as? [String: Any] {
                        if let nameChunk = function["name"] as? String, !nameChunk.isEmpty {
                            pending.name.append(nameChunk)
                        }
                        if let argsChunk = function["arguments"] as? String {
                            pending.arguments.append(argsChunk)
                            argDelta = argsChunk
                        }
                    }

                    let shouldAnnounce = !pending.announced && !pending.name.isEmpty
                    if shouldAnnounce {
                        pending.announced = true
                    }
                    toolCallsByIndex[index] = pending

                    if shouldAnnounce || !argDelta.isEmpty {
                        continuation.yield(
                            .toolInputDelta(
                                id: pending.id,
                                name: pending.name,
                                partialJSON: argDelta
                            )
                        )
                    }
                }
            }
        }

        finalizeTurn()
    }

    private static func buildOpenAIMessages(
        systemPrompt: String,
        messages: [LCAgentMessage]
    ) -> [[String: Any]] {
        var result: [[String: Any]] = []

        if !systemPrompt.isEmpty {
            result.append([
                "role": "system",
                "content": systemPrompt
            ])
        }

        for message in messages {
            let toolResults: [LCAgentToolResultPayload] = message.blocks.compactMap { block in
                if case .toolResult(let payload) = block { return payload }
                return nil
            }
            let toolCalls: [LCAgentToolCall] = message.blocks.compactMap { block in
                if case .toolUse(let call) = block { return call }
                return nil
            }
            let textContent = message.plainText

            if !toolResults.isEmpty {
                var trailingImages: [(name: String, base64: String)] = []

                for toolResult in toolResults {
                    let body = toolResult.isError ? "Error: \(toolResult.content)" : toolResult.content
                    result.append([
                        "role": "tool",
                        "tool_call_id": toolResult.toolUseId,
                        "content": body
                    ])
                    if let imageBase64 = toolResult.imageBase64, !imageBase64.isEmpty {
                        trailingImages.append((name: toolResult.name, base64: imageBase64))
                    }
                }

                // Extract tool-result PNGs into a trailing `role: user` multimodal image_url message.
                if !trailingImages.isEmpty || !textContent.isEmpty {
                    if trailingImages.isEmpty {
                        result.append([
                            "role": "user",
                            "content": textContent
                        ])
                    } else {
                        var parts: [[String: Any]] = []
                        let caption = textContent.isEmpty
                            ? "Image output captured from tool \(trailingImages.map(\.name).joined(separator: ", ")):"
                            : textContent
                        parts.append([
                            "type": "text",
                            "text": caption
                        ])
                        for image in trailingImages {
                            parts.append([
                                "type": "image_url",
                                "image_url": [
                                    "url": "data:image/png;base64,\(image.base64)"
                                ]
                            ])
                        }
                        result.append([
                            "role": "user",
                            "content": parts
                        ])
                    }
                }
            } else if message.role == .assistant {
                var entry: [String: Any] = ["role": "assistant"]
                if !toolCalls.isEmpty {
                    entry["content"] = textContent.isEmpty ? NSNull() : textContent
                    entry["tool_calls"] = toolCalls.map { call -> [String: Any] in
                        [
                            "id": call.id,
                            "type": "function",
                            "function": [
                                "name": call.name,
                                "arguments": call.inputJSON.isEmpty ? "{}" : call.inputJSON
                            ]
                        ]
                    }
                } else {
                    entry["content"] = textContent
                }
                result.append(entry)
            } else {
                result.append([
                    "role": "user",
                    "content": textContent
                ])
            }
        }

        return result
    }

    // MARK: - 3. Native Google Gemini

    private static func streamGeminiNative(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation
    ) async throws {
        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let apiKey = try requireAPIKeyIfNeeded(for: config.activeProvider)
        let endpoint = try resolveGeminiStreamURL(baseURL: baseURL, modelID: config.selectedModelID)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty {
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        }

        var body: [String: Any] = [
            "contents": buildGeminiContents(messages)
        ]

        if !systemPrompt.isEmpty {
            body["systemInstruction"] = [
                "parts": [
                    ["text": systemPrompt]
                ]
            ]
        }

        if !tools.isEmpty {
            let declarations: [[String: Any]] = tools.map { tool in
                var declaration: [String: Any] = [
                    "name": tool.name,
                    "description": tool.description
                ]
                let sanitized = sanitizeSchemaForGemini(.object(tool.inputSchema))
                if let schemaDict = sanitized as? [String: Any], !schemaDict.isEmpty {
                    declaration["parameters"] = schemaDict
                }
                return declaration
            }
            body["tools"] = [
                ["functionDeclarations": declarations]
            ]
        }

        let lowerModel = config.selectedModelID.lowercased()
        if config.enableThinking && (lowerModel.contains("2.5") || lowerModel.contains("thinking") || lowerModel.contains("gemini-3")) {
            body["generationConfig"] = [
                "thinkingConfig": [
                    "includeThoughts": true
                ]
            ]
        }

        request.httpBody = try serializeJSON(body)

        let (bytes, _) = try await RetryingBackend.bytes(for: request)

        var textBuffer = ""
        var thinkingBuffer = ""
        var toolCalls: [LCAgentToolCall] = []
        var usage = LCAgentTokenUsage()
        var stopReason = "STOP"

        try await streamSSEEvents(from: bytes) { _, data in
            guard !data.isEmpty, data != "[DONE]" else { return }
            guard let json = parseJSONObject(data) else { return }

            if let errorDict = json["error"] as? [String: Any] {
                let code = (errorDict["code"] as? Int) ?? 500
                let message = (errorDict["message"] as? String) ?? data
                throw classifyProviderError(statusCode: code, rawBody: message)
            }

            if let usageMeta = json["usageMetadata"] as? [String: Any] {
                if let promptCount = usageMeta["promptTokenCount"] as? Int {
                    usage.inputTokens = promptCount
                }
                let candidatesCount = (usageMeta["candidatesTokenCount"] as? Int) ?? 0
                let thoughtsCount = (usageMeta["thoughtsTokenCount"] as? Int) ?? 0
                if candidatesCount + thoughtsCount > 0 {
                    usage.outputTokens = candidatesCount + thoughtsCount
                }
                if let cachedCount = usageMeta["cachedContentTokenCount"] as? Int {
                    usage.cachedTokens = cachedCount
                }
            }

            guard let candidates = json["candidates"] as? [[String: Any]],
                  let candidate = candidates.first else {
                return
            }

            if let finishReason = candidate["finishReason"] as? String, !finishReason.isEmpty {
                stopReason = finishReason
            }

            guard let content = candidate["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else {
                return
            }

            for part in parts {
                if let isThought = part["thought"] as? Bool, isThought,
                   let thoughtText = part["text"] as? String, !thoughtText.isEmpty {
                    thinkingBuffer.append(thoughtText)
                    continuation.yield(.thinkingDelta(thoughtText))
                } else if let text = part["text"] as? String, !text.isEmpty {
                    textBuffer.append(text)
                    continuation.yield(.textDelta(text))
                }

                if let functionCall = part["functionCall"] as? [String: Any],
                   let name = functionCall["name"] as? String, !name.isEmpty {
                    let callID = (functionCall["id"] as? String) ?? "gemini_\(UUID().uuidString.prefix(12))"
                    let argsObj = functionCall["args"] ?? [:]
                    let argsJSON = serializeCompactJSONString(argsObj) ?? "{}"
                    let toolCall = LCAgentToolCall(id: callID, name: name, inputJSON: argsJSON)
                    toolCalls.append(toolCall)
                    continuation.yield(.toolInputDelta(id: callID, name: name, partialJSON: argsJSON))
                }
            }
        }

        var blocks: [LCAgentContentBlock] = []
        if !thinkingBuffer.isEmpty {
            blocks.append(.thinking(thinkingBuffer))
        }
        if !textBuffer.isEmpty {
            blocks.append(.text(textBuffer))
        }
        for call in toolCalls {
            blocks.append(.toolUse(call))
        }

        continuation.yield(.completedTurn(blocks: blocks, usage: usage, stopReason: stopReason))
    }

    private static func buildGeminiContents(_ messages: [LCAgentMessage]) -> [[String: Any]] {
        var result: [[String: Any]] = []

        func appendParts(role: String, parts: [[String: Any]]) {
            guard !parts.isEmpty else { return }
            if var last = result.last,
               let lastRole = last["role"] as? String,
               lastRole == role,
               var existingParts = last["parts"] as? [[String: Any]] {
                existingParts.append(contentsOf: parts)
                last["parts"] = existingParts
                result[result.count - 1] = last
            } else {
                result.append([
                    "role": role,
                    "parts": parts
                ])
            }
        }

        for message in messages {
            let geminiRole = (message.role == .assistant) ? "model" : "user"
            var parts: [[String: Any]] = []

            for block in message.blocks {
                switch block {
                case .text(let text):
                    if !text.isEmpty {
                        parts.append(["text": text])
                    }
                case .thinking:
                    break
                case .toolUse(let call):
                    let args = parseJSONObject(call.inputJSON) ?? [:]
                    parts.append([
                        "functionCall": [
                            "name": call.name,
                            "args": args
                        ]
                    ])
                case .toolResult(let payload):
                    parts.append([
                        "functionResponse": [
                            "name": payload.name,
                            "response": [
                                "result": payload.content,
                                "isError": payload.isError
                            ]
                        ]
                    ])
                    if let imageBase64 = payload.imageBase64, !imageBase64.isEmpty {
                        parts.append([
                            "inlineData": [
                                "mimeType": "image/png",
                                "data": imageBase64
                            ]
                        ])
                    }
                }
            }

            appendParts(role: geminiRole, parts: parts)
        }

        return result
    }

    private static func sanitizeSchemaForGemini(_ value: LCJSONValue) -> Any {
        let disallowedKeys: Set<String> = ["$schema", "$id", "additionalProperties", "default", "examples"]
        switch value {
        case .object(let dict):
            var sanitized: [String: Any] = [:]
            for (key, nested) in dict where !disallowedKeys.contains(key) {
                sanitized[key] = sanitizeSchemaForGemini(nested)
            }
            return sanitized
        case .array(let array):
            return array.map { sanitizeSchemaForGemini($0) }
        default:
            return value.toFoundationObject()
        }
    }

    // MARK: - 4. Apple FoundationModels (On-Device)

    private static func streamAppleFoundationModels(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation
    ) async throws {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, macOS 26.0, *) {
            let model = SystemLanguageModel.default
            switch model.availability {
            case .available:
                break
            case .unavailable(let reason):
                throw LCAgentError.appleOnDeviceUnavailable(appleUnavailableDescription(for: reason))
            }

            let instructionsText = buildAppleInstructions(systemPrompt: systemPrompt, tools: tools)
            let promptText = buildAppleTranscriptPrompt(messages: messages)

            let session = LanguageModelSession(
                model: model,
                instructions: Instructions(instructionsText)
            )

            var accumulated = ""
            var usage = LCAgentTokenUsage()

            do {
                let responseStream = session.streamResponse(to: Prompt(promptText))
                for try await snapshot in responseStream {
                    try Task.checkCancellation()
                    let current = snapshot.content
                    if current.count > accumulated.count && current.hasPrefix(accumulated) {
                        let delta = String(current.dropFirst(accumulated.count))
                        if !delta.isEmpty {
                            continuation.yield(.textDelta(delta))
                        }
                    } else if current != accumulated {
                        let shared = current.commonPrefix(with: accumulated)
                        let delta = String(current.dropFirst(shared.count))
                        if !delta.isEmpty {
                            continuation.yield(.textDelta(delta))
                        }
                    }
                    accumulated = current

                    if #available(iOS 27.0, macOS 27.0, *) {
                        usage = LCAgentTokenUsage(
                            inputTokens: snapshot.usage.input.totalTokenCount,
                            outputTokens: snapshot.usage.output.totalTokenCount,
                            cachedTokens: snapshot.usage.input.cachedTokenCount
                        )
                    }
                }
            } catch is CancellationError {
                throw LCAgentError.cancelled
            } catch {
                if #available(iOS 27.0, macOS 27.0, *) {
                    if let lmError = error as? LanguageModelError, case .contextSizeExceeded = lmError {
                        throw LCAgentError.contextWindowExceeded
                    }
                }
                throw LCAgentError.appleOnDeviceUnavailable(error.localizedDescription)
            }

            let blocks: [LCAgentContentBlock] = accumulated.isEmpty ? [] : [.text(accumulated)]
            continuation.yield(.completedTurn(blocks: blocks, usage: usage, stopReason: "end_turn"))
            return
        }
        #endif
        throw LCAgentError.appleOnDeviceUnavailable("Apple FoundationModels requires iOS 26.0+ on an Apple Intelligence-capable device.")
    }

    #if canImport(FoundationModels)
    @available(iOS 26.0, macOS 26.0, *)
    private static func appleUnavailableDescription(
        for reason: SystemLanguageModel.Availability.UnavailableReason
    ) -> String {
        switch reason {
        case .deviceNotEligible:
            return "This device does not support Apple Intelligence on-device models."
        case .appleIntelligenceNotEnabled:
            return "Apple Intelligence is turned off. Enable it in Settings to use on-device models."
        case .modelNotReady:
            return "Apple Intelligence on-device model assets are still downloading or preparing."
        @unknown default:
            return "Apple Intelligence on-device model is currently unavailable."
        }
    }
    #endif

    private static func buildAppleInstructions(
        systemPrompt: String,
        tools: [LCAgentToolDefinition]
    ) -> String {
        var parts: [String] = []
        let trimmedSystem = systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSystem.isEmpty {
            parts.append(trimmedSystem)
        }
        if !tools.isEmpty {
            let names = tools.map(\.name).joined(separator: ", ")
            parts.append("Note: You are running in Apple On-Device mode. Available workspace tools (\(names)) cannot be invoked directly; provide direct, concise guidance and code.")
        }
        return parts.joined(separator: "\n\n")
    }

    private static func buildAppleTranscriptPrompt(messages: [LCAgentMessage]) -> String {
        let lines: [String] = messages.compactMap { message in
            var segments: [String] = []
            for block in message.blocks {
                switch block {
                case .text(let text) where !text.isEmpty:
                    segments.append(text)
                case .toolUse(let call):
                    segments.append("[Tool Call \(call.name): \(call.inputJSON)]")
                case .toolResult(let payload):
                    segments.append("[Tool Result \(payload.name): \(payload.content)]")
                default:
                    break
                }
            }
            guard !segments.isEmpty else { return nil }
            let prefix: String
            switch message.role {
            case .user: prefix = "User"
            case .assistant: prefix = "Assistant"
            case .tool: prefix = "Tool"
            }
            return "\(prefix): \(segments.joined(separator: "\n"))"
        }
        return lines.joined(separator: "\n\n")
    }

    // MARK: - Model Discovery & Connection Test

    private static func fetchModelsStrict(config: LCAgentProviderConfig) async throws -> [LCAgentModelOption] {
        let provider = config.activeProvider
        let wireFormat = config.activeWireFormat

        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let apiKey = try requireAPIKeyIfNeeded(for: provider)

        let endpoint: URL
        switch wireFormat {
        case .claudeMessages:
            endpoint = resolveClaudeModelsURL(baseURL: baseURL)
        case .openAIChat:
            endpoint = resolveOpenAIModelsURL(baseURL: baseURL)
        case .geminiNative:
            endpoint = resolveGeminiModelsURL(baseURL: baseURL)
        case .appleOnDevice:
            return LCAgentProviderKind.appleFoundationModels.fallbackModels
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        switch wireFormat {
        case .claudeMessages:
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let apiKey, !apiKey.isEmpty {
                request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            }
        case .openAIChat:
            if let apiKey, !apiKey.isEmpty {
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            if provider == .openRouter {
                request.setValue("https://livecontainer.app", forHTTPHeaderField: "HTTP-Referer")
                request.setValue("LiveContainer Studio", forHTTPHeaderField: "X-Title")
            }
        case .geminiNative:
            if let apiKey, !apiKey.isEmpty {
                request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            }
        case .appleOnDevice:
            break
        }

        let (data, _) = try await RetryingBackend.data(for: request)
        return parseModelListResponse(data: data, provider: provider, wireFormat: wireFormat)
    }

    private static func parseModelListResponse(
        data: Data,
        provider: LCAgentProviderKind,
        wireFormat: LCAgentWireFormat
    ) -> [LCAgentModelOption] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return []
        }

        let fallbackLookup = Dictionary(
            uniqueKeysWithValues: provider.fallbackModels.map { ($0.id, $0) }
        )

        if wireFormat == .geminiNative {
            guard let rawModels = root["models"] as? [[String: Any]] else {
                return []
            }
            return rawModels.compactMap { item -> LCAgentModelOption? in
                guard let fullName = item["name"] as? String else { return nil }
                if let methods = item["supportedGenerationMethods"] as? [String],
                   !methods.contains("generateContent") {
                    return nil
                }
                let cleanID = fullName.hasPrefix("models/") ? String(fullName.dropFirst("models/".count)) : fullName
                if let known = fallbackLookup[cleanID] {
                    return known
                }
                let displayName = (item["displayName"] as? String) ?? cleanID
                let inputLimit = (item["inputTokenLimit"] as? Int) ?? 1_048_576
                let lower = cleanID.lowercased()
                return LCAgentModelOption(
                    id: cleanID,
                    displayName: displayName,
                    provider: provider,
                    contextWindow: inputLimit,
                    supportsThinking: lower.contains("2.5") || lower.contains("thinking") || lower.contains("gemini-3"),
                    supportsVision: lower.contains("gemini")
                )
            }
        }

        let rawList: [[String: Any]]
        if let dataArray = root["data"] as? [[String: Any]] {
            rawList = dataArray
        } else if let modelsArray = root["models"] as? [[String: Any]] {
            rawList = modelsArray
        } else {
            return []
        }

        var parsed: [LCAgentModelOption] = rawList.compactMap { item -> LCAgentModelOption? in
            guard let id = (item["id"] as? String) ?? (item["name"] as? String), !id.isEmpty else {
                return nil
            }
            if let known = fallbackLookup[id] {
                return known
            }
            let displayName = (item["display_name"] as? String)
                ?? (item["name"] as? String)
                ?? id
            let contextWindow = (item["context_length"] as? Int)
                ?? (item["context_window"] as? Int)
                ?? defaultContextWindow(for: id, provider: provider)
            let lower = id.lowercased()
            let supportsThinking = lower.contains("reasoner")
                || lower.contains("r1")
                || lower.contains("o1")
                || lower.contains("o3")
                || lower.contains("o4")
                || lower.contains("claude-sonnet-4")
                || lower.contains("claude-opus-4")
                || lower.contains("claude-haiku-4")
                || lower.contains("claude-3-7")
                || lower.contains("thinking")
            let supportsVision = lower.contains("claude-3")
                || lower.contains("claude-sonnet-4")
                || lower.contains("claude-opus-4")
                || lower.contains("claude-haiku-4")
                || lower.contains("gpt-4")
                || lower.contains("o3")
                || lower.contains("o4")
                || lower.contains("gemini")
                || lower.contains("vision")

            return LCAgentModelOption(
                id: id,
                displayName: displayName,
                provider: provider,
                contextWindow: contextWindow,
                supportsThinking: supportsThinking,
                supportsVision: supportsVision
            )
        }

        if provider == .openAI {
            let excludedSubstrings = ["whisper", "tts", "dall-e", "embedding", "moderation", "babbage", "davinci", "audio", "transcribe", "realtime"]
            let filtered = parsed.filter { option in
                let lower = option.id.lowercased()
                return !excludedSubstrings.contains(where: { lower.contains($0) })
            }
            if !filtered.isEmpty {
                parsed = filtered
            }
        }

        return parsed
    }

    private static func defaultContextWindow(for modelID: String, provider: LCAgentProviderKind) -> Int {
        let lower = modelID.lowercased()
        if lower.contains("gemini") { return 1_048_576 }
        if lower.contains("gpt-4.1") { return 1_000_000 }
        if lower.contains("claude") { return 200_000 }
        if provider == .openAI { return 128_000 }
        return 128_000
    }

    private static func probeCustomEndpointWithMinimalTurn(config: LCAgentProviderConfig) async throws -> String {
        let probeMessage = LCAgentMessage(role: .user, blocks: [.text("Reply with OK.")])
        let stream = streamTurn(config: config, systemPrompt: "", messages: [probeMessage], tools: [])
        for try await event in stream {
            if case .completedTurn = event {
                return "Connected to \(config.activeProvider.displayName) (\(config.selectedModelID))."
            }
        }
        return "Connected to \(config.activeProvider.displayName)."
    }

    // MARK: - URL & Credential Helpers

    private static func resolveAPIKey(for provider: LCAgentProviderKind) -> String? {
        if let key = LCAgentKeychain.loadAPIKey(for: provider), !key.isEmpty {
            return key
        }
        if provider == .custom, let oauth = LCAgentKeychain.loadOAuthToken(account: "custom"), !oauth.isEmpty {
            return oauth
        }
        return nil
    }

    private static func requireAPIKeyIfNeeded(for provider: LCAgentProviderKind) throws -> String? {
        let key = resolveAPIKey(for: provider)
        if provider.requiresAPIKey && (key == nil || key?.isEmpty == true) {
            throw LCAgentError.missingAPIKey(provider)
        }
        return key
    }

    private static func trimmedPathURL(_ baseURL: URL) -> URL {
        var string = baseURL.absoluteString
        while string.hasSuffix("/") && string.count > 8 {
            string.removeLast()
        }
        return URL(string: string) ?? baseURL
    }

    private static func resolveClaudeMessagesURL(baseURL: URL) -> URL {
        let clean = trimmedPathURL(baseURL)
        let path = clean.path
        if path.hasSuffix("/messages") {
            return clean
        }
        if path.hasSuffix("/v1") {
            return clean.appendingPathComponent("messages")
        }
        return clean.appendingPathComponent("v1").appendingPathComponent("messages")
    }

    private static func resolveClaudeModelsURL(baseURL: URL) -> URL {
        let clean = trimmedPathURL(baseURL)
        let path = clean.path
        if path.hasSuffix("/messages") {
            return clean.deletingLastPathComponent().appendingPathComponent("models")
        }
        if path.hasSuffix("/v1") {
            return clean.appendingPathComponent("models")
        }
        return clean.appendingPathComponent("v1").appendingPathComponent("models")
    }

    private static func resolveOpenAIChatURL(baseURL: URL) -> URL {
        let clean = trimmedPathURL(baseURL)
        if clean.path.hasSuffix("/chat/completions") {
            return clean
        }
        return clean.appendingPathComponent("chat").appendingPathComponent("completions")
    }

    private static func resolveOpenAIModelsURL(baseURL: URL) -> URL {
        let clean = trimmedPathURL(baseURL)
        if clean.path.hasSuffix("/chat/completions") {
            return clean
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("models")
        }
        return clean.appendingPathComponent("models")
    }

    private static func resolveGeminiStreamURL(baseURL: URL, modelID: String) throws -> URL {
        let clean = trimmedPathURL(baseURL)
        let bareModel = modelID.hasPrefix("models/") ? String(modelID.dropFirst("models/".count)) : modelID
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:?#[]@"))
        let encodedModel = bareModel.addingPercentEncoding(withAllowedCharacters: allowed) ?? bareModel
        let prefix = clean.path.contains("/v1beta") ? clean.absoluteString : "\(clean.absoluteString)/v1beta"
        let fullString = "\(prefix)/models/\(encodedModel):streamGenerateContent?alt=sse"
        guard let url = URL(string: fullString) else {
            throw LCAgentError.invalidEndpointURL("Could not build Gemini endpoint URL for model '\(modelID)'.")
        }
        return url
    }

    private static func resolveGeminiModelsURL(baseURL: URL) -> URL {
        let clean = trimmedPathURL(baseURL)
        if clean.path.contains("/v1beta") {
            return clean.appendingPathComponent("models")
        }
        return clean.appendingPathComponent("v1beta").appendingPathComponent("models")
    }

    // MARK: - SSE Byte Stream & JSON Helpers

    private static func streamSSEEvents(
        from bytes: URLSession.AsyncBytes,
        onEvent: (String?, String) throws -> Void
    ) async throws {
        var parser = LCSSEParser()
        var chunk = Data()
        chunk.reserveCapacity(4_096)

        for try await byte in bytes {
            try Task.checkCancellation()
            chunk.append(byte)
            if byte == 0x0A || chunk.count >= 4_096 {
                let events = parser.feed(chunk)
                chunk.removeAll(keepingCapacity: true)
                for event in events {
                    try onEvent(event.event, event.data)
                }
            }
        }

        if !chunk.isEmpty {
            for event in parser.feed(chunk) {
                try onEvent(event.event, event.data)
            }
        }
        for event in parser.finish() {
            try onEvent(event.event, event.data)
        }
    }

    private static func serializeJSON(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [])
    }

    private static func serializeCompactJSONString(_ object: Any) -> String? {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else {
            return nil
        }
        return string
    }

    private static func parseJSONObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    fileprivate static func classifyProviderError(statusCode: Int, rawBody: String) -> LCAgentError {
        let extracted = extractErrorMessage(from: rawBody)
        let scrubbed = LCAgentKeychain.scrubSecrets(from: extracted)
        let truncated = scrubbed.count > 1_000 ? String(scrubbed.prefix(1_000)) + "…" : scrubbed

        let lower = truncated.lowercased()
        let contextKeywords = [
            "context_length_exceeded",
            "maximum context length",
            "context window",
            "prompt is too long",
            "too many tokens",
            "token count exceeds",
            "exceeds the maximum number of tokens",
            "request too large"
        ]
        if [400, 413, 422, 500].contains(statusCode) && contextKeywords.contains(where: { lower.contains($0) }) {
            return .contextWindowExceeded
        }

        return .httpError(statusCode, truncated)
    }

    private static func extractErrorMessage(from rawBody: String) -> String {
        if let json = parseJSONObject(rawBody) {
            if let errDict = json["error"] as? [String: Any] {
                if let message = errDict["message"] as? String, !message.isEmpty {
                    return message
                }
            } else if let errString = json["error"] as? String, !errString.isEmpty {
                return errString
            }
            if let message = json["message"] as? String, !message.isEmpty {
                return message
            }
        }
        return rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Retrying HTTP Backend

    private enum RetryingBackend {
        private static let maxRetries = 3
        private static let maxRetryAfterSeconds: TimeInterval = 60.0
        private static let retryableStatusCodes: Set<Int> = [429, 502, 503, 529]
        private static let retryableURLErrorCodes: Set<URLError.Code> = [
            .networkConnectionLost,
            .timedOut,
            .notConnectedToInternet
        ]

        static func bytes(for request: URLRequest) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    let (asyncBytes, response) = try await URLSession.shared.bytes(for: request)
                    guard let httpResponse = response as? HTTPURLResponse else {
                        throw LCAgentError.networkError("Received non-HTTP response from provider.")
                    }

                    if (200...299).contains(httpResponse.statusCode) {
                        return (asyncBytes, httpResponse)
                    }

                    let errorBody = await collectErrorBody(from: asyncBytes, maxBytes: 16_384)
                    if retryableStatusCodes.contains(httpResponse.statusCode), attempt < maxRetries {
                        let delay = retryDelay(for: httpResponse, attempt: attempt)
                        attempt += 1
                        try await Task.sleep(for: .seconds(delay))
                        continue
                    }

                    throw LCAgentLLMClient.classifyProviderError(
                        statusCode: httpResponse.statusCode,
                        rawBody: errorBody
                    )
                } catch let error as URLError {
                    if error.code == .cancelled {
                        throw LCAgentError.cancelled
                    }
                    if retryableURLErrorCodes.contains(error.code), attempt < maxRetries {
                        let delay = exponentialBackoff(attempt: attempt)
                        attempt += 1
                        try await Task.sleep(for: .seconds(delay))
                        continue
                    }
                    throw LCAgentError.networkError(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
                }
            }
        }

        static func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    let (data, response) = try await URLSession.shared.data(for: request)
                    guard let httpResponse = response as? HTTPURLResponse else {
                        throw LCAgentError.networkError("Received non-HTTP response from provider.")
                    }

                    if (200...299).contains(httpResponse.statusCode) {
                        return (data, httpResponse)
                    }

                    let errorBody = String(data: data, encoding: .utf8) ?? ""
                    if retryableStatusCodes.contains(httpResponse.statusCode), attempt < maxRetries {
                        let delay = retryDelay(for: httpResponse, attempt: attempt)
                        attempt += 1
                        try await Task.sleep(for: .seconds(delay))
                        continue
                    }

                    throw LCAgentLLMClient.classifyProviderError(
                        statusCode: httpResponse.statusCode,
                        rawBody: errorBody
                    )
                } catch let error as URLError {
                    if error.code == .cancelled {
                        throw LCAgentError.cancelled
                    }
                    if retryableURLErrorCodes.contains(error.code), attempt < maxRetries {
                        let delay = exponentialBackoff(attempt: attempt)
                        attempt += 1
                        try await Task.sleep(for: .seconds(delay))
                        continue
                    }
                    throw LCAgentError.networkError(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
                }
            }
        }

        private static func collectErrorBody(from bytes: URLSession.AsyncBytes, maxBytes: Int) async -> String {
            var collected = Data()
            collected.reserveCapacity(min(maxBytes, 4_096))
            do {
                for try await byte in bytes {
                    collected.append(byte)
                    if collected.count >= maxBytes {
                        break
                    }
                }
            } catch {
                // Best-effort read of error body.
            }
            return String(decoding: collected, as: UTF8.self)
        }

        private static func retryDelay(for response: HTTPURLResponse, attempt: Int) -> TimeInterval {
            if let retryAfterHeader = response.value(forHTTPHeaderField: "Retry-After"),
               let parsed = parseRetryAfter(retryAfterHeader) {
                return min(max(parsed, 0.25), maxRetryAfterSeconds)
            }
            return exponentialBackoff(attempt: attempt)
        }

        private static func exponentialBackoff(attempt: Int) -> TimeInterval {
            let base = pow(2.0, Double(attempt))
            let jitter = Double.random(in: 0.0...0.5)
            return min(base + jitter, maxRetryAfterSeconds)
        }

        private static func parseRetryAfter(_ header: String) -> TimeInterval? {
            let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
            if let seconds = Double(trimmed), seconds.isFinite {
                return max(0, seconds)
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let targetDate = formatter.date(from: trimmed) {
                return max(0, targetDate.timeIntervalSinceNow)
            }
            return nil
        }
    }
}
