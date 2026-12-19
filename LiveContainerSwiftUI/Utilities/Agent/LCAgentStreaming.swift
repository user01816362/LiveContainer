//
//  LCAgentStreaming.swift
//  LiveContainerSwiftUI
//
//  Incremental SSE parser, partial JSON live-write scanner, pre-flight message normalizer,
//  WAIT-vs-STOP retrying HTTP backend, and multi-provider LLM streaming client
//  (Anthropic, OpenAI Chat/Responses, Azure OpenAI, Gemini/Vertex AI, AWS Bedrock,
//  DeepSeek, OpenRouter, xAI, Groq, Mistral, Custom/Local, Apple FoundationModels).
//

import Foundation
import CryptoKit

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

// MARK: - Redirect-Safe Ephemeral Session Delegate

private final class LCAgentRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private static let safeCrossHostHeaders: Set<String> = [
        "accept",
        "accept-encoding",
        "accept-language",
        "anthropic-version",
        "content-length",
        "content-type",
        "http-referer",
        "user-agent",
        "x-title"
    ]

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let original = task.originalRequest ?? task.currentRequest
        let originalHost = original?.url?.host?.lowercased()
        let newHost = request.url?.host?.lowercased()
        let originalScheme = original?.url?.scheme?.lowercased()
        let newScheme = request.url?.scheme?.lowercased()

        let sameHost = (originalHost != nil && originalHost == newHost)
        let isHTTPSUpgrade = (originalScheme == "http" && newScheme == "https")
        let isHTTPSDowngrade = (originalScheme == "https" && newScheme == "http")

        var redirected = request

        // Preserve POST method & body on 307/308, and on same-host HTTP->HTTPS 301/302 upgrades.
        if let original,
           original.httpMethod?.uppercased() == "POST",
           (response.statusCode == 307
            || response.statusCode == 308
            || ((response.statusCode == 301 || response.statusCode == 302) && sameHost && isHTTPSUpgrade)) {
            redirected.httpMethod = "POST"
            if redirected.httpBody == nil {
                redirected.httpBody = original.httpBody
            }
            if redirected.value(forHTTPHeaderField: "Content-Type") == nil,
               let contentType = original.value(forHTTPHeaderField: "Content-Type") {
                redirected.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
        }

        if sameHost && !isHTTPSDowngrade {
            // Preserve auth and custom headers across same-host redirects (e.g. scheme/trailing-slash redirects).
            if let originalHeaders = original?.allHTTPHeaderFields {
                for (name, value) in originalHeaders {
                    if redirected.value(forHTTPHeaderField: name) == nil {
                        redirected.setValue(value, forHTTPHeaderField: name)
                    }
                }
            }
        } else {
            // Strip ALL sensitive auth headers (standard and custom) on cross-host redirect or HTTPS downgrade.
            if let currentHeaders = redirected.allHTTPHeaderFields {
                for name in currentHeaders.keys {
                    if !Self.safeCrossHostHeaders.contains(name.lowercased()) {
                        redirected.setValue(nil, forHTTPHeaderField: name)
                    }
                }
            }
            redirected.setValue(nil, forHTTPHeaderField: "Authorization")
            redirected.setValue(nil, forHTTPHeaderField: "x-api-key")
            redirected.setValue(nil, forHTTPHeaderField: "x-goog-api-key")
            redirected.setValue(nil, forHTTPHeaderField: "api-key")
            redirected.setValue(nil, forHTTPHeaderField: "cf-aig-authorization")
            redirected.setValue(nil, forHTTPHeaderField: "Cookie")
        }

        if redirected.value(forHTTPHeaderField: "User-Agent") == nil {
            redirected.setValue("LiveContainerStudio/1.0 (iOS; LiveContainer)", forHTTPHeaderField: "User-Agent")
        }

        completionHandler(redirected)
    }
}

// MARK: - Pre-Flight Message Normalizer

private enum LCMessageNormalizer {
    private static let base62Alphabet: [Character] = Array(
        "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
    )

    static func normalize(
        _ messages: [LCAgentMessage],
        config: LCAgentProviderConfig
    ) -> [LCAgentMessage] {
        let scrubbed = scrubMessages(messages)
        let repaired = repairOrphanToolCalls(scrubbed)
        if needsMistralToolIDRemap(config: config) {
            return remapMistralToolCallIDs(repaired)
        }
        return repaired
    }

    // MARK: Pass 1: UTF-16 Surrogate & Empty Block Scrubbing

    private static func scrubMessages(_ messages: [LCAgentMessage]) -> [LCAgentMessage] {
        var result: [LCAgentMessage] = []
        result.reserveCapacity(messages.count)

        for message in messages {
            var cleanedBlocks: [LCAgentContentBlock] = []
            cleanedBlocks.reserveCapacity(message.blocks.count)

            for block in message.blocks {
                switch block {
                case .text(let text):
                    let cleaned = scrubString(text)
                    if !cleaned.isEmpty {
                        cleanedBlocks.append(.text(cleaned))
                    }
                case .thinking(let thought):
                    let cleaned = scrubString(thought)
                    if !cleaned.isEmpty {
                        cleanedBlocks.append(.thinking(cleaned))
                    }
                case .toolUse(let call):
                    let cleanedInput = scrubString(call.inputJSON)
                    cleanedBlocks.append(
                        .toolUse(
                            LCAgentToolCall(
                                id: call.id,
                                name: call.name,
                                inputJSON: cleanedInput.isEmpty ? "{}" : cleanedInput,
                                thoughtSignature: call.thoughtSignature
                            )
                        )
                    )
                case .toolResult(let payload):
                    let cleanedContent = scrubString(payload.content)
                    cleanedBlocks.append(
                        .toolResult(
                            LCAgentToolResultPayload(
                                toolUseId: payload.toolUseId,
                                name: payload.name,
                                content: cleanedContent,
                                isError: payload.isError,
                                imageBase64: payload.imageBase64
                            )
                        )
                    )
                case .image(let dataBase64, let mimeType, let caption):
                    let cleanedCaption = caption.map(scrubString).flatMap { $0.isEmpty ? nil : $0 }
                    if !dataBase64.isEmpty || cleanedCaption != nil {
                        cleanedBlocks.append(
                            .image(dataBase64: dataBase64, mimeType: mimeType, caption: cleanedCaption)
                        )
                    }
                case .providerReasoning(let provider, let text, let signature, let opaqueData):
                    // Preserve signed/opaque reasoning payloads byte-for-byte (e.g. Anthropic signatures, OpenAI encrypted_content).
                    if signature != nil || opaqueData != nil {
                        cleanedBlocks.append(
                            .providerReasoning(
                                provider: provider,
                                text: text,
                                signature: signature,
                                opaqueData: opaqueData
                            )
                        )
                    } else if let text {
                        let cleaned = scrubString(text)
                        if !cleaned.isEmpty {
                            cleanedBlocks.append(
                                .providerReasoning(
                                    provider: provider,
                                    text: cleaned,
                                    signature: nil,
                                    opaqueData: nil
                                )
                            )
                        }
                    }
                }
            }

            guard !cleanedBlocks.isEmpty else { continue }
            result.append(
                LCAgentMessage(
                    id: message.id,
                    role: message.role,
                    blocks: cleanedBlocks,
                    createdAt: message.createdAt,
                    usage: message.usage,
                    attachedContextLabels: message.attachedContextLabels
                )
            )
        }

        return result
    }

    private static func scrubString(_ text: String) -> String {
        guard !text.isEmpty else { return text }

        // Remove lone UTF-16 surrogates (e.g. from bridged ObjC/JSON strings) while keeping valid surrogate pairs.
        let units = Array(text.utf16)
        var validUnits: [UInt16] = []
        validUnits.reserveCapacity(units.count)
        var idx = 0
        while idx < units.count {
            let unit = units[idx]
            if (0xD800...0xDBFF).contains(unit) {
                if idx + 1 < units.count, (0xDC00...0xDFFF).contains(units[idx + 1]) {
                    validUnits.append(unit)
                    validUnits.append(units[idx + 1])
                    idx += 2
                    continue
                }
                idx += 1
                continue
            } else if (0xDC00...0xDFFF).contains(unit) {
                idx += 1
                continue
            }
            validUnits.append(unit)
            idx += 1
        }

        let utf16Cleaned = String(decoding: validUnits, as: UTF16.self)

        // Strip NUL, disallowed C0 control chars (keeping \t, \n, \r), DEL (0x7F), and Unicode noncharacters.
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(utf16Cleaned.unicodeScalars.count)
        for scalar in utf16Cleaned.unicodeScalars {
            let value = scalar.value
            if value == 0x09 || value == 0x0A || value == 0x0D {
                scalars.append(scalar)
            } else if value < 0x20 || value == 0x7F || value == 0xFFFE || value == 0xFFFF {
                continue
            } else {
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    // MARK: Pass 2: Orphan Tool Call Repair

    private static func repairOrphanToolCalls(_ messages: [LCAgentMessage]) -> [LCAgentMessage] {
        var repaired: [LCAgentMessage] = []
        repaired.reserveCapacity(messages.count)

        var i = 0
        while i < messages.count {
            let message = messages[i]

            guard message.role == .assistant else {
                // Strip any orphan .toolResult blocks that are not immediately preceded by a matching assistant .toolUse.
                let filteredBlocks = message.blocks.filter { block in
                    if case .toolResult = block { return false }
                    return true
                }
                if !filteredBlocks.isEmpty {
                    if filteredBlocks.count == message.blocks.count {
                        repaired.append(message)
                    } else {
                        repaired.append(
                            LCAgentMessage(
                                id: message.id,
                                role: message.role,
                                blocks: filteredBlocks,
                                createdAt: message.createdAt,
                                usage: message.usage,
                                attachedContextLabels: message.attachedContextLabels
                            )
                        )
                    }
                }
                i += 1
                continue
            }

            repaired.append(message)

            let toolCalls: [LCAgentToolCall] = message.blocks.compactMap { block in
                if case .toolUse(let call) = block { return call }
                return nil
            }
            guard !toolCalls.isEmpty else {
                i += 1
                continue
            }

            let expectedCallIDs = Set(toolCalls.map(\.id))

            // Collect all tool results from the immediately following tool/result messages
            // before the next plain user message, assistant message, or end of history,
            // stripping any unmatched or duplicate .toolResult blocks.
            var matchedResultIDs: Set<String> = []
            var j = i + 1
            while j < messages.count {
                let candidate = messages[j]
                let candidateHasToolResult = candidate.blocks.contains { block in
                    if case .toolResult = block { return true }
                    return false
                }
                let isToolResultTurn = (candidate.role == .tool)
                    || (candidate.role == .user && candidateHasToolResult)
                guard isToolResultTurn else {
                    break
                }

                var keptBlocks: [LCAgentContentBlock] = []
                keptBlocks.reserveCapacity(candidate.blocks.count)
                for block in candidate.blocks {
                    if case .toolResult(let payload) = block {
                        guard expectedCallIDs.contains(payload.toolUseId),
                              !matchedResultIDs.contains(payload.toolUseId) else {
                            continue
                        }
                        matchedResultIDs.insert(payload.toolUseId)
                        keptBlocks.append(block)
                    } else {
                        keptBlocks.append(block)
                    }
                }

                if !keptBlocks.isEmpty {
                    if keptBlocks.count == candidate.blocks.count {
                        repaired.append(candidate)
                    } else {
                        repaired.append(
                            LCAgentMessage(
                                id: candidate.id,
                                role: candidate.role,
                                blocks: keptBlocks,
                                createdAt: candidate.createdAt,
                                usage: candidate.usage,
                                attachedContextLabels: candidate.attachedContextLabels
                            )
                        )
                    }
                }
                j += 1
            }

            let missingCalls = toolCalls.filter { !matchedResultIDs.contains($0.id) }
            if !missingCalls.isEmpty {
                let syntheticBlocks: [LCAgentContentBlock] = missingCalls.map { call in
                    .toolResult(
                        LCAgentToolResultPayload(
                            toolUseId: call.id,
                            name: call.name,
                            content: "Tool execution was interrupted before completion.",
                            isError: true
                        )
                    )
                }
                repaired.append(LCAgentMessage(role: .tool, blocks: syntheticBlocks))
            }

            i = j
        }

        return repaired
    }

    // MARK: Pass 3: Mistral 9-Char Tool Call ID Bijective Remapper

    private static func needsMistralToolIDRemap(config: LCAgentProviderConfig) -> Bool {
        if config.activeProvider == .mistral {
            return true
        }
        if config.activeProvider == .custom || config.activeProvider == .openRouter {
            let lower = config.selectedModelID.lowercased()
            return lower.contains("mistral")
                || lower.contains("mixtral")
                || lower.contains("codestral")
                || lower.contains("devstral")
        }
        return false
    }

    private static func remapMistralToolCallIDs(_ messages: [LCAgentMessage]) -> [LCAgentMessage] {
        var forwardMap: [String: String] = [:]
        var usedMappedIDs: Set<String> = []

        func mapID(_ original: String) -> String {
            if let existing = forwardMap[original] {
                return existing
            }
            var salt = 0
            var candidate = deterministicBase62ID(from: original)
            while usedMappedIDs.contains(candidate) {
                salt += 1
                candidate = deterministicBase62ID(from: "\(original)#\(salt)")
            }
            forwardMap[original] = candidate
            usedMappedIDs.insert(candidate)
            return candidate
        }

        return messages.map { message in
            let remappedBlocks: [LCAgentContentBlock] = message.blocks.map { block in
                switch block {
                case .toolUse(let call):
                    return .toolUse(
                        LCAgentToolCall(
                            id: mapID(call.id),
                            name: call.name,
                            inputJSON: call.inputJSON,
                            thoughtSignature: call.thoughtSignature
                        )
                    )
                case .toolResult(let payload):
                    return .toolResult(
                        LCAgentToolResultPayload(
                            toolUseId: mapID(payload.toolUseId),
                            name: payload.name,
                            content: payload.content,
                            isError: payload.isError,
                            imageBase64: payload.imageBase64
                        )
                    )
                case .text, .thinking, .image, .providerReasoning:
                    return block
                }
            }
            return LCAgentMessage(
                id: message.id,
                role: message.role,
                blocks: remappedBlocks,
                createdAt: message.createdAt,
                usage: message.usage,
                attachedContextLabels: message.attachedContextLabels
            )
        }
    }

    private static func deterministicBase62ID(from input: String) -> String {
        let digest = Array(SHA256.hash(data: Data(input.utf8)))
        // 62^9 < 2^54 < 2^64, so 8 bytes of SHA-256 yield 9 deterministic Base62 chars.
        var value: UInt64 = 0
        for i in 0..<8 {
            value = (value << 8) | UInt64(digest[i])
        }
        var chars: [Character] = []
        chars.reserveCapacity(9)
        for _ in 0..<9 {
            let idx = Int(value % 62)
            chars.append(base62Alphabet[idx])
            value /= 62
        }
        return String(chars)
    }
}

// MARK: - Rate-Limit Cooldown Circuit Breaker

private actor LCAgentModelCooldown {
    private var cooldowns: [String: Date] = [:]

    private static func key(provider: LCAgentProviderKind, modelId: String) -> String {
        "\(provider.rawValue)|\(modelId)"
    }

    func remainingCooldown(provider: LCAgentProviderKind, modelId: String, now: Date = Date()) -> TimeInterval? {
        cooldowns = cooldowns.filter { $0.value > now }
        guard let expiry = cooldowns[Self.key(provider: provider, modelId: modelId)] else {
            return nil
        }
        let remaining = expiry.timeIntervalSince(now)
        return remaining > 0 ? remaining : nil
    }

    func markRateLimited(
        provider: LCAgentProviderKind,
        modelId: String,
        duration: TimeInterval = 60,
        now: Date = Date()
    ) {
        let clamped = min(max(duration.isFinite ? duration : 60, 5), 600)
        let end = now.addingTimeInterval(clamped)
        let cacheKey = Self.key(provider: provider, modelId: modelId)
        if let existing = cooldowns[cacheKey], existing > end {
            cooldowns[cacheKey] = existing
        } else {
            cooldowns[cacheKey] = end
        }
    }
}

// MARK: - Multi-Provider LLM Client

enum LCAgentLLMClient {
    private static let redirectDelegate = LCAgentRedirectDelegate()
    private static let modelCooldown = LCAgentModelCooldown()

    private static let apiSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.httpAdditionalHeaders = [
            "User-Agent": "LiveContainerStudio/1.0 (iOS; LiveContainer)"
        ]
        return URLSession(configuration: configuration, delegate: redirectDelegate, delegateQueue: nil)
    }()

    static func sniffBase64ImageMIMEType(_ base64: String) -> String {
        let trimmed = base64.drop(while: { $0.isWhitespace || $0.isNewline })
        var payload = trimmed
        let head = trimmed.prefix(64)
        if head.count >= 20, let commaIndex = head.firstIndex(of: ",") {
            let meta = head[..<commaIndex].lowercased()
            if meta.hasPrefix("data:image/") && meta.hasSuffix(";base64") {
                let mime = String(meta.dropFirst(5).dropLast(7))
                switch mime {
                case "image/jpeg", "image/jpg":
                    return "image/jpeg"
                case "image/png":
                    return "image/png"
                case "image/gif":
                    return "image/gif"
                case "image/webp":
                    return "image/webp"
                case "image/bmp", "image/x-ms-bmp":
                    return "image/bmp"
                default:
                    payload = trimmed[trimmed.index(after: commaIndex)...]
                }
            }
        }
        if payload.hasPrefix("/9j/") { return "image/jpeg" }
        if payload.hasPrefix("iVBOR") { return "image/png" }
        if payload.hasPrefix("R0lGOD") { return "image/gif" }
        if payload.hasPrefix("UklGR") { return "image/webp" }
        if payload.hasPrefix("Qk") { return "image/bmp" }
        return "image/png"
    }

    static func streamTurn(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride? = nil,
        fallbackConfig: LCAgentProviderConfig? = nil,
        fallbackCredentialOverride: LCAgentCredentialOverride? = nil,
        fallbackTools: [LCAgentToolDefinition]? = nil
    ) -> AsyncThrowingStream<LCAgentStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await executeStreamTurnWithFallback(
                        config: config,
                        systemPrompt: systemPrompt,
                        messages: messages,
                        tools: tools,
                        credentialOverride: credentialOverride,
                        fallbackConfig: fallbackConfig,
                        fallbackCredentialOverride: fallbackCredentialOverride,
                        fallbackTools: fallbackTools,
                        continuation: continuation
                    )
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: LCAgentError.cancelled)
                } catch let error as RateLimitedStreamError {
                    continuation.finish(throwing: error.underlying)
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

    static func fetchModelCatalog(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride? = nil
    ) async throws -> LCAgentModelCatalogResult {
        try Task.checkCancellation()
        let provider = config.activeProvider
        if config.activeWireFormat == .appleOnDevice || provider == .appleFoundationModels {
            return LCAgentModelCatalogResult(
                models: LCAgentProviderKind.appleFoundationModels.fallbackModels,
                isFallback: false,
                fetchError: nil
            )
        }

        do {
            let models = try await fetchModelsStrict(config: config, credentialOverride: credentialOverride)
            if models.isEmpty {
                return LCAgentModelCatalogResult(
                    models: provider.fallbackModels,
                    isFallback: true,
                    fetchError: "Endpoint returned an empty model list; showing built-in defaults."
                )
            }
            return LCAgentModelCatalogResult(
                models: models,
                isFallback: false,
                fetchError: nil
            )
        } catch is CancellationError {
            throw LCAgentError.cancelled
        } catch LCAgentError.cancelled {
            throw LCAgentError.cancelled
        } catch {
            let cleanError = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            return LCAgentModelCatalogResult(
                models: provider.fallbackModels,
                isFallback: true,
                fetchError: cleanError
            )
        }
    }

    static func fetchAvailableModels(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride? = nil
    ) async throws -> [LCAgentModelOption] {
        let result = try await fetchModelCatalog(config: config, credentialOverride: credentialOverride)
        return result.models
    }

    static func testConnection(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride? = nil
    ) async throws -> LCAgentConnectionTestResult {
        let startTime = Date()
        func elapsedMs() -> Int {
            max(0, Int(Date().timeIntervalSince(startTime) * 1000))
        }

        let provider = config.activeProvider
        let wireFormat = config.activeWireFormat

        if wireFormat == .appleOnDevice || provider == .appleFoundationModels {
            #if canImport(FoundationModels)
            if #available(iOS 26.0, macOS 26.0, *) {
                let model = SystemLanguageModel.default
                switch model.availability {
                case .available:
                    return LCAgentConnectionTestResult(
                        message: "Apple On-Device Foundation Models ready.",
                        fetchedModels: LCAgentProviderKind.appleFoundationModels.fallbackModels,
                        probeUsedFallback: false,
                        latencyMs: elapsedMs()
                    )
                case .unavailable(let reason):
                    throw LCAgentError.appleOnDeviceUnavailable(appleUnavailableDescription(for: reason))
                }
            }
            #endif
            throw LCAgentError.appleOnDeviceUnavailable("Apple FoundationModels is unavailable on this OS.")
        }

        if wireFormat == .awsBedrockConverse || provider == .awsBedrock {
            let extraHeaders = config.sanitizedExtraHeaders()
            do {
                let models = try await LCAgentBedrockClient.fetchModels(
                    config: config,
                    session: apiSession,
                    credentialOverride: credentialOverride,
                    extraHeaders: extraHeaders
                )
                let message = models.isEmpty
                    ? "Connected to AWS Bedrock (\(config.normalizedAWSRegion))."
                    : "Connected to AWS Bedrock (\(models.count) models available in \(config.normalizedAWSRegion))."
                return LCAgentConnectionTestResult(
                    message: message,
                    fetchedModels: models,
                    probeUsedFallback: false,
                    latencyMs: elapsedMs()
                )
            } catch let error as LCAgentError {
                if case .httpError(let code, _) = error, [403, 404, 405, 501].contains(code) {
                    let probeSummary = try await LCAgentBedrockClient.probeConverse(
                        config: config,
                        session: apiSession,
                        credentialOverride: credentialOverride,
                        extraHeaders: extraHeaders
                    )
                    let trimmedSummary = probeSummary.trimmingCharacters(in: .whitespacesAndNewlines)
                    let message = trimmedSummary.isEmpty
                        ? "Connected to AWS Bedrock via Converse probe (model list returned HTTP \(code))."
                        : trimmedSummary
                    return LCAgentConnectionTestResult(
                        message: message,
                        fetchedModels: [],
                        probeUsedFallback: true,
                        latencyMs: elapsedMs()
                    )
                }
                throw error
            }
        }

        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let credential = try await resolveCredential(config: config, credentialOverride: credentialOverride)

        // Legacy Azure deployment URLs (/openai/deployments/<name>?api-version=...) do not expose /models.
        if provider == .azureOpenAI && isLegacyAzureDeploymentURL(baseURL) {
            try await probeEndpointWithNonStreamingRequest(
                config: config,
                baseURL: baseURL,
                credential: credential,
                credentialOverride: credentialOverride
            )
            return LCAgentConnectionTestResult(
                message: "Connected to Azure OpenAI deployment.",
                fetchedModels: [],
                probeUsedFallback: true,
                latencyMs: elapsedMs()
            )
        }

        // OpenRouter's /models endpoint is public; verify the API key via GET /api/v1/key first.
        if provider == .openRouter {
            let keyURL = resolveOpenRouterKeyURL(baseURL: baseURL)
            var keyRequest = URLRequest(url: keyURL)
            keyRequest.httpMethod = "GET"
            keyRequest.timeoutInterval = 30
            applyRequestHeaders(to: &keyRequest, config: config, credential: credential, isStreaming: false)
            _ = try await RetryingBackend.data(for: keyRequest, provider: .openRouter)

            let fetched = (try? await fetchModelsStrict(config: config, credentialOverride: credentialOverride)) ?? []
            let message = fetched.isEmpty
                ? "Connected to OpenRouter (API key verified)."
                : "Connected to OpenRouter (\(fetched.count) models available)."
            return LCAgentConnectionTestResult(
                message: message,
                fetchedModels: fetched,
                probeUsedFallback: false,
                latencyMs: elapsedMs()
            )
        }

        do {
            let models = try await fetchModelsStrict(config: config, credentialOverride: credentialOverride)
            let message = models.isEmpty
                ? "Connected to \(provider.displayName)."
                : "Connected to \(provider.displayName) (\(models.count) models available)."
            return LCAgentConnectionTestResult(
                message: message,
                fetchedModels: models,
                probeUsedFallback: false,
                latencyMs: elapsedMs()
            )
        } catch let error as LCAgentError {
            // Scoped keys, gateways, or WAF rules may block GET /models (403/404/405/501) while allowing chat POST.
            if case .httpError(let code, _) = error, [403, 404, 405, 501].contains(code) {
                try await probeEndpointWithNonStreamingRequest(
                    config: config,
                    baseURL: baseURL,
                    credential: credential,
                    credentialOverride: credentialOverride
                )
                return LCAgentConnectionTestResult(
                    message: "Connected to \(provider.displayName) via chat probe (/models returned HTTP \(code)).",
                    fetchedModels: [],
                    probeUsedFallback: true,
                    latencyMs: elapsedMs()
                )
            }
            throw error
        }
    }

    // MARK: - Stream Dispatch & Zero-Delta Retry Wrapper

    private final class StreamDeltaTracker: @unchecked Sendable {
        private let lock = NSLock()
        private var emittedVisibleDelta = false

        var hasEmittedVisibleDelta: Bool {
            lock.lock()
            defer { lock.unlock() }
            return emittedVisibleDelta
        }

        func markVisibleDelta() {
            lock.lock()
            emittedVisibleDelta = true
            lock.unlock()
        }
    }

    private enum RetryableStreamFailure: Error, Sendable {
        case transient(underlying: LCAgentError, suggestedDelay: TimeInterval?, reason: String)
        case stopImmediately(LCAgentError, suggestedDelay: TimeInterval? = nil)
    }

    private struct RateLimitedStreamError: Error, Sendable {
        let underlying: LCAgentError
        let suggestedDelay: TimeInterval?
    }

    private static func isRateLimitedError(_ error: LCAgentError) -> Bool {
        if case .httpError(429, _) = error {
            return true
        }
        return false
    }

    private static func shouldFallback(on error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError {
            return false
        }
        if let urlError = error as? URLError, urlError.code == .cancelled {
            return false
        }
        if let rateLimited = error as? RateLimitedStreamError {
            return rateLimited.underlying.errorKind != .cancelled
        }
        if let agentError = error as? LCAgentError {
            switch agentError {
            case .cancelled, .missingAPIKey, .oauthError, .invalidEndpointURL:
                return false
            case .httpError(let statusCode, _):
                if statusCode == 401 || statusCode == 403 {
                    return false
                }
                return agentError.errorKind != .auth && agentError.errorKind != .cancelled
            case .networkError, .contextWindowExceeded, .appleOnDeviceUnavailable:
                return agentError.errorKind != .auth && agentError.errorKind != .cancelled
            }
        }
        let kind = LCAgentError.classifyErrorKind(from: error)
        return kind != .auth && kind != .cancelled && kind != .invalidURL
    }

    private static func executeStreamTurnWithFallback(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride?,
        fallbackConfig: LCAgentProviderConfig?,
        fallbackCredentialOverride: LCAgentCredentialOverride?,
        fallbackTools: [LCAgentToolDefinition]? = nil,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()

        let primaryModelID = config.selectedModelID
        let effectiveFallback: LCAgentProviderConfig? = {
            guard let fallbackConfig else { return nil }
            let trimmedPrimary = primaryModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedFallback = fallbackConfig.selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
            if fallbackConfig.activeProvider == config.activeProvider && trimmedFallback == trimmedPrimary {
                return nil
            }
            return fallbackConfig
        }()
        let resolvedFallbackOverride: LCAgentCredentialOverride? = fallbackCredentialOverride
            ?? (effectiveFallback?.activeProvider == config.activeProvider ? credentialOverride : nil)
        let resolvedFallbackTools = fallbackTools ?? tools

        if let fallback = effectiveFallback,
           let remaining = await modelCooldown.remainingCooldown(
               provider: config.activeProvider,
               modelId: primaryModelID
           ) {
            let remainingSeconds = max(1, Int(ceil(remaining)))
            continuation.yield(
                .retryStatus(
                    attempt: 0,
                    delaySeconds: 0,
                    reason: "Primary rate-limited (\(remainingSeconds)s left) — using \(fallback.selectedModelID)"
                )
            )
            try await executeStreamTurn(
                config: fallback,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: resolvedFallbackTools,
                credentialOverride: resolvedFallbackOverride,
                continuation: continuation
            )
            return
        }

        let primaryTracker = StreamDeltaTracker()

        do {
            try await executeStreamTurn(
                config: config,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: primaryTracker,
                fastFailOnRateLimit: effectiveFallback != nil
            )
        } catch let rateLimited as RateLimitedStreamError {
            await modelCooldown.markRateLimited(
                provider: config.activeProvider,
                modelId: primaryModelID,
                duration: rateLimited.suggestedDelay ?? 60
            )
            guard let fallback = effectiveFallback,
                  !primaryTracker.hasEmittedVisibleDelta,
                  !Task.isCancelled else {
                throw rateLimited.underlying
            }
            continuation.yield(
                .retryStatus(
                    attempt: 0,
                    delaySeconds: 0,
                    reason: "Primary rate-limited — using \(fallback.selectedModelID)"
                )
            )
            try await executeStreamTurn(
                config: fallback,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: resolvedFallbackTools,
                credentialOverride: resolvedFallbackOverride,
                continuation: continuation
            )
        } catch {
            if let agentError = error as? LCAgentError, isRateLimitedError(agentError) {
                await modelCooldown.markRateLimited(
                    provider: config.activeProvider,
                    modelId: primaryModelID,
                    duration: 60
                )
            }
            guard let fallback = effectiveFallback,
                  !primaryTracker.hasEmittedVisibleDelta,
                  shouldFallback(on: error) else {
                throw error
            }
            continuation.yield(
                .retryStatus(
                    attempt: 0,
                    delaySeconds: 0,
                    reason: "Primary failed — using \(fallback.selectedModelID)"
                )
            )
            try await executeStreamTurn(
                config: fallback,
                systemPrompt: systemPrompt,
                messages: messages,
                tools: resolvedFallbackTools,
                credentialOverride: resolvedFallbackOverride,
                continuation: continuation
            )
        }
    }

    private static func executeWithStreamRetry(
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil,
        fastFailOnRateLimit: Bool = false,
        operation: (StreamDeltaTracker) async throws -> Void
    ) async throws {
        var retryAttempt = 0
        while true {
            try Task.checkCancellation()
            let tracker = outerTracker ?? StreamDeltaTracker()
            do {
                try await operation(tracker)
                return
            } catch is CancellationError {
                throw LCAgentError.cancelled
            } catch LCAgentError.cancelled {
                throw LCAgentError.cancelled
            } catch let failure as RetryableStreamFailure {
                let trackRateLimit = (outerTracker != nil) && !tracker.hasEmittedVisibleDelta
                switch failure {
                case .stopImmediately(let finalError, let suggestedDelay):
                    if trackRateLimit && isRateLimitedError(finalError) {
                        throw RateLimitedStreamError(underlying: finalError, suggestedDelay: suggestedDelay)
                    }
                    throw finalError
                case .transient(let underlying, let suggestedDelay, let reason):
                    if trackRateLimit && isRateLimitedError(underlying) && fastFailOnRateLimit {
                        throw RateLimitedStreamError(underlying: underlying, suggestedDelay: suggestedDelay)
                    }
                    guard !tracker.hasEmittedVisibleDelta, retryAttempt < LCRetryPolicy.maxRetries else {
                        if trackRateLimit && isRateLimitedError(underlying) {
                            throw RateLimitedStreamError(underlying: underlying, suggestedDelay: suggestedDelay)
                        }
                        throw underlying
                    }
                    retryAttempt += 1
                    let delay = suggestedDelay ?? LCRetryPolicy.exponentialBackoff(attempt: retryAttempt - 1)
                    continuation.yield(.retryStatus(attempt: retryAttempt, delaySeconds: delay, reason: reason))
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
            } catch let error as LCAgentError {
                if !tracker.hasEmittedVisibleDelta {
                    if isRateLimitedError(error) && fastFailOnRateLimit {
                        throw RateLimitedStreamError(underlying: error, suggestedDelay: nil)
                    }
                    if retryAttempt < LCRetryPolicy.maxRetries,
                       let reason = LCRetryPolicy.retryableReason(for: error) {
                        retryAttempt += 1
                        let delay = LCRetryPolicy.exponentialBackoff(attempt: retryAttempt - 1)
                        continuation.yield(.retryStatus(attempt: retryAttempt, delaySeconds: delay, reason: reason))
                        try await Task.sleep(for: .seconds(delay))
                        continue
                    }
                }
                throw error
            } catch let error as URLError {
                if error.code == .cancelled {
                    throw LCAgentError.cancelled
                }
                if !tracker.hasEmittedVisibleDelta,
                   retryAttempt < LCRetryPolicy.maxRetries,
                   LCRetryPolicy.retryableURLErrorCodes.contains(error.code) {
                    retryAttempt += 1
                    let delay = LCRetryPolicy.exponentialBackoff(attempt: retryAttempt - 1)
                    let reason = LCRetryPolicy.reasonDescription(for: error)
                    continuation.yield(.retryStatus(attempt: retryAttempt, delaySeconds: delay, reason: reason))
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
                throw LCAgentError.networkError(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
            }
        }
    }

    private static func executeStreamTurn(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride?,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil,
        fastFailOnRateLimit: Bool = false
    ) async throws {
        try Task.checkCancellation()

        // Run pre-flight message normalization before EVERY wire encoder.
        let normalizedMessages = LCMessageNormalizer.normalize(messages, config: config)

        switch config.activeWireFormat {
        case .claudeMessages:
            try await streamClaudeMessages(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: outerTracker,
                fastFailOnRateLimit: fastFailOnRateLimit
            )
        case .openAIChat:
            try await streamOpenAIChat(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: outerTracker,
                fastFailOnRateLimit: fastFailOnRateLimit
            )
        case .openAIResponses:
            try await streamOpenAIResponses(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: outerTracker,
                fastFailOnRateLimit: fastFailOnRateLimit
            )
        case .geminiNative:
            try await streamGeminiNative(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                credentialOverride: credentialOverride,
                continuation: continuation,
                outerTracker: outerTracker,
                fastFailOnRateLimit: fastFailOnRateLimit
            )
        case .awsBedrockConverse:
            let extraHeaders = config.sanitizedExtraHeaders()
            if let outerTracker {
                let (proxyStream, proxyContinuation) = AsyncThrowingStream<LCAgentStreamEvent, Error>.makeStream()
                let bedrockTask = Task {
                    do {
                        if let credentialOverride {
                            try await LCAgentBedrockClient.streamConverse(
                                config: config,
                                session: apiSession,
                                systemPrompt: systemPrompt,
                                messages: normalizedMessages,
                                tools: tools,
                                credentialOverride: credentialOverride,
                                extraHeaders: extraHeaders,
                                continuation: proxyContinuation
                            )
                        } else {
                            try await LCAgentBedrockClient.streamConverse(
                                config: config,
                                session: apiSession,
                                systemPrompt: systemPrompt,
                                messages: normalizedMessages,
                                tools: tools,
                                extraHeaders: extraHeaders,
                                continuation: proxyContinuation
                            )
                        }
                        proxyContinuation.finish()
                    } catch {
                        proxyContinuation.finish(throwing: error)
                    }
                }
                try await withTaskCancellationHandler {
                    defer { bedrockTask.cancel() }
                    for try await event in proxyStream {
                        switch event {
                        case .textDelta, .thinkingDelta, .toolInputDelta:
                            outerTracker.markVisibleDelta()
                            continuation.yield(event)
                        case .completedTurn(let blocks, _, _):
                            if !blocks.isEmpty {
                                outerTracker.markVisibleDelta()
                            }
                            continuation.yield(event)
                        case .retryStatus(_, let delay, let reason)
                            where fastFailOnRateLimit
                                && !outerTracker.hasEmittedVisibleDelta
                                && reason.contains("429"):
                            try Task.checkCancellation()
                            bedrockTask.cancel()
                            throw RateLimitedStreamError(
                                underlying: .httpError(429, reason),
                                suggestedDelay: delay
                            )
                        case .retryStatus:
                            continuation.yield(event)
                        }
                    }
                } onCancel: {
                    bedrockTask.cancel()
                }
            } else if let credentialOverride {
                try await LCAgentBedrockClient.streamConverse(
                    config: config,
                    session: apiSession,
                    systemPrompt: systemPrompt,
                    messages: normalizedMessages,
                    tools: tools,
                    credentialOverride: credentialOverride,
                    extraHeaders: extraHeaders,
                    continuation: continuation
                )
            } else {
                try await LCAgentBedrockClient.streamConverse(
                    config: config,
                    session: apiSession,
                    systemPrompt: systemPrompt,
                    messages: normalizedMessages,
                    tools: tools,
                    extraHeaders: extraHeaders,
                    continuation: continuation
                )
            }
        case .appleOnDevice:
            try await streamAppleFoundationModels(
                config: config,
                systemPrompt: systemPrompt,
                messages: normalizedMessages,
                tools: tools,
                continuation: continuation,
                outerTracker: outerTracker
            )
        }
    }

    // MARK: - 1. Anthropic Claude Messages

    private struct ClaudeThinkingConfiguration {
        let thinkingPayload: [String: Any]
        let outputConfig: [String: Any]?
        let maxTokens: Int
        let betaHeaders: [String]
    }

    private static func streamClaudeMessages(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride?,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil,
        fastFailOnRateLimit: Bool = false
    ) async throws {
        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let credential = try await resolveCredential(config: config, credentialOverride: credentialOverride)
        let endpoint = resolveAnthropicMessagesURL(baseURL: baseURL)

        let modelID = config.selectedModelID
        let thinkingConfig = claudeThinkingConfiguration(for: modelID, config: config, messages: messages)
        let enablePromptCaching = config.enableAnthropicPromptCaching
        let useAnthropicToolSearch = LCAgentToolsetRouter.supportsAnthropicToolSearch(config: config)
            && tools.contains(where: { $0.deferLoading })

        var anthropicBetas = thinkingConfig?.betaHeaders ?? []
        if useAnthropicToolSearch {
            anthropicBetas.append(LCAgentToolsetRouter.anthropicToolSearchBetaHeader)
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyRequestHeaders(
            to: &request,
            config: config,
            credential: credential,
            isStreaming: true,
            anthropicBetas: anthropicBetas
        )

        var body: [String: Any] = [
            "model": modelID,
            "max_tokens": thinkingConfig?.maxTokens ?? 8_192,
            "stream": true
        ]

        // Omit temperature / top_p whenever thinking is enabled (Anthropic rejects them with extended thinking).
        if let thinkingConfig {
            body["thinking"] = thinkingConfig.thinkingPayload
            if let outputConfig = thinkingConfig.outputConfig {
                body["output_config"] = outputConfig
            }
        }

        if !systemPrompt.isEmpty {
            let parts = splitSystemPrompt(systemPrompt)
            if enablePromptCaching {
                var systemBlocks: [[String: Any]] = [
                    [
                        "type": "text",
                        "text": parts.stablePrefix,
                        "cache_control": ["type": "ephemeral"]
                    ]
                ]
                if let dynamicSuffix = parts.dynamicSuffix {
                    systemBlocks.append([
                        "type": "text",
                        "text": dynamicSuffix
                    ])
                }
                body["system"] = systemBlocks
            } else {
                body["system"] = parts.joinedPlain
            }
        }

        if !tools.isEmpty {
            var mappedTools: [[String: Any]] = []
            mappedTools.reserveCapacity(tools.count + (useAnthropicToolSearch ? 1 : 0))
            if useAnthropicToolSearch {
                mappedTools.append([
                    "type": LCAgentToolsetRouter.anthropicToolSearchType,
                    "name": LCAgentToolsetRouter.anthropicToolSearchName
                ])
            }
            for tool in tools {
                var entry: [String: Any] = [
                    "name": tool.name,
                    "description": tool.description,
                    "input_schema": tool.inputSchema.mapValues { $0.toFoundationObject() }
                ]
                if useAnthropicToolSearch && tool.deferLoading {
                    entry["defer_loading"] = true
                }
                mappedTools.append(entry)
            }
            if enablePromptCaching,
               let lastCacheableIdx = mappedTools.lastIndex(where: { ($0["defer_loading"] as? Bool) != true }) {
                mappedTools[lastCacheableIdx]["cache_control"] = ["type": "ephemeral"]
            }
            body["tools"] = mappedTools
        }

        body["messages"] = buildClaudeMessages(messages, enablePromptCaching: enablePromptCaching)
        request.httpBody = try serializeJSON(body)

        let preparedRequest = request

        try await executeWithStreamRetry(
            continuation: continuation,
            outerTracker: outerTracker,
            fastFailOnRateLimit: fastFailOnRateLimit
        ) { deltaTracker in
            let (bytes, _) = try await RetryingBackend.openStreamOnce(
                for: preparedRequest,
                provider: config.activeProvider
            )

            enum ActiveClaudeBlock {
                case text(String)
                case thinking(text: String, signature: String)
                case redactedThinking(data: String)
                case toolUse(id: String, name: String, json: String)
            }

            var blocksByIndex: [Int: ActiveClaudeBlock] = [:]
            var usage = LCAgentTokenUsage()
            var uncachedInputTokens = 0
            var cacheReadTokens = 0
            var cacheWriteTokens = 0
            var stopReason = "end_turn"
            var didEmitCompleted = false

            func syncInputUsage() {
                usage.cacheReadTokens = cacheReadTokens
                usage.cacheWriteTokens = cacheWriteTokens
                usage.cachedTokens = cacheReadTokens
                usage.inputTokens = uncachedInputTokens + cacheReadTokens + cacheWriteTokens
            }

            func finalizeTurn() {
                guard !didEmitCompleted else { return }
                didEmitCompleted = true
                let orderedBlocks: [LCAgentContentBlock] = blocksByIndex.keys.sorted().compactMap { index in
                    guard let block = blocksByIndex[index] else { return nil }
                    switch block {
                    case .text(let text):
                        return text.isEmpty ? nil : .text(text)
                    case .thinking(let thought, let signature):
                        if !signature.isEmpty {
                            return .providerReasoning(
                                provider: "anthropic_thinking",
                                text: thought,
                                signature: signature,
                                opaqueData: nil
                            )
                        }
                        return thought.isEmpty ? nil : .thinking(thought)
                    case .redactedThinking(let data):
                        return data.isEmpty
                            ? nil
                            : .providerReasoning(
                                provider: "anthropic_redacted",
                                text: nil,
                                signature: nil,
                                opaqueData: data
                            )
                    case .toolUse(let id, let name, let json):
                        let normalized = json.trimmingCharacters(in: .whitespacesAndNewlines)
                        return .toolUse(
                            LCAgentToolCall(
                                id: id,
                                name: name,
                                inputJSON: normalized.isEmpty ? "{}" : normalized
                            )
                        )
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
                        if let input = intValue(rawUsage["input_tokens"]) {
                            uncachedInputTokens = input
                        }
                        if let cacheRead = intValue(rawUsage["cache_read_input_tokens"]) {
                            cacheReadTokens = cacheRead
                        }
                        if let cacheCreate = intValue(rawUsage["cache_creation_input_tokens"]) {
                            cacheWriteTokens = cacheCreate
                        }
                        syncInputUsage()
                        if let output = intValue(rawUsage["output_tokens"]) {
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
                            deltaTracker.markVisibleDelta()
                            continuation.yield(.textDelta(initial))
                        }
                    case "thinking":
                        let initial = (contentBlock["thinking"] as? String) ?? ""
                        let initialSignature = (contentBlock["signature"] as? String) ?? ""
                        blocksByIndex[index] = .thinking(text: initial, signature: initialSignature)
                        if !initial.isEmpty {
                            deltaTracker.markVisibleDelta()
                            continuation.yield(.thinkingDelta(initial))
                        }
                    case "redacted_thinking":
                        let opaque = (contentBlock["data"] as? String) ?? ""
                        blocksByIndex[index] = .redactedThinking(data: opaque)
                    case "tool_use":
                        let id = (contentBlock["id"] as? String) ?? "toolu_\(UUID().uuidString.prefix(12))"
                        let name = (contentBlock["name"] as? String) ?? "unknown_tool"
                        blocksByIndex[index] = .toolUse(id: id, name: name, json: "")
                        deltaTracker.markVisibleDelta()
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
                            deltaTracker.markVisibleDelta()
                            continuation.yield(.textDelta(text))
                        }
                    case "thinking_delta":
                        if let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                            if case .thinking(let existingText, let existingSig) = blocksByIndex[index] {
                                blocksByIndex[index] = .thinking(text: existingText + thinking, signature: existingSig)
                            } else {
                                blocksByIndex[index] = .thinking(text: thinking, signature: "")
                            }
                            deltaTracker.markVisibleDelta()
                            continuation.yield(.thinkingDelta(thinking))
                        }
                    case "signature_delta":
                        if let sigChunk = delta["signature"] as? String, !sigChunk.isEmpty {
                            if case .thinking(let existingText, let existingSig) = blocksByIndex[index] {
                                blocksByIndex[index] = .thinking(text: existingText, signature: existingSig + sigChunk)
                            } else {
                                blocksByIndex[index] = .thinking(text: "", signature: sigChunk)
                            }
                        }
                    case "input_json_delta":
                        if let partial = delta["partial_json"] as? String {
                            if case .toolUse(let id, let name, let existing) = blocksByIndex[index] {
                                blocksByIndex[index] = .toolUse(id: id, name: name, json: existing + partial)
                                if !partial.isEmpty {
                                    deltaTracker.markVisibleDelta()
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
                        if let output = intValue(rawUsage["output_tokens"]) {
                            usage.outputTokens = output
                        }
                        var inputChanged = false
                        if let input = intValue(rawUsage["input_tokens"]) {
                            uncachedInputTokens = input
                            inputChanged = true
                        }
                        if let cacheRead = intValue(rawUsage["cache_read_input_tokens"]) {
                            cacheReadTokens = cacheRead
                            inputChanged = true
                        }
                        if let cacheCreate = intValue(rawUsage["cache_creation_input_tokens"]) {
                            cacheWriteTokens = cacheCreate
                            inputChanged = true
                        }
                        if inputChanged {
                            syncInputUsage()
                        }
                    }

                case "message_stop":
                    finalizeTurn()

                case "error":
                    let errorDict = json["error"] as? [String: Any]
                    let errorType = (errorDict?["type"] as? String)?.lowercased() ?? ""
                    let rawMessage = (errorDict?["message"] as? String) ?? data
                    let mappedStatusCode: Int
                    switch errorType {
                    case "overloaded_error":
                        mappedStatusCode = 529
                    case "rate_limit_error":
                        mappedStatusCode = 429
                    case "authentication_error":
                        mappedStatusCode = 401
                    case "permission_error":
                        mappedStatusCode = 403
                    case "invalid_request_error":
                        mappedStatusCode = 400
                    default:
                        mappedStatusCode = 500
                    }
                    throw classifyProviderError(
                        statusCode: mappedStatusCode,
                        body: rawMessage,
                        provider: config.activeProvider
                    )

                default:
                    break
                }
            }

            finalizeTurn()
        }
    }

    /// Returns true for Claude models supporting adaptive thinking (4.6, 4.7, 4.8, 4.9, 5.x+).
    /// These models use `thinking: {type: "adaptive"}` and must never receive deprecated `budget_tokens`.
    static func isAnthropicAdaptiveThinkingModel(_ modelID: String) -> Bool {
        let lower = modelID.lowercased()
        guard lower.contains("claude") else { return false }
        let markers = [
            "4-6", "4.6",
            "4-7", "4.7",
            "4-8", "4.8",
            "4-9", "4.9",
            "claude-5", "claude-opus-5", "claude-sonnet-5", "claude-haiku-5",
            "claude-6"
        ]
        return markers.contains(where: { lower.contains($0) })
    }

    /// Detects image-generation models across Gemini, OpenRouter, OpenAI, and xAI.
    static func isImageGenerationModelID(_ modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("-image")
            || lower.contains("image-preview")
            || lower.contains("nano-banana")
            || lower.contains("gpt-image")
            || lower.contains("dall-e")
            || lower.contains("imagen")
            || lower.contains("grok-2-image")
            || lower.contains("flux")
            || lower.contains("ideogram")
            || lower.contains("recraft")
            || lower.contains("seedream")
            || lower.contains("stable-diffusion")
            || lower.contains("sdxl")
    }

    /// Resolves the concrete reasoning effort for providers/models that lack native dynamic thinking.
    /// Respects explicit user overrides, disables when `enableThinking == false` or `.off`,
    /// and applies a fast complexity heuristic when `reasoningEffort == .auto`.
    static func effectiveReasoningEffort(
        config: LCAgentProviderConfig,
        messages: [LCAgentMessage]
    ) -> LCAgentReasoningEffort {
        guard config.enableThinking && !config.reasoningEffort.isDisabled else {
            return .off
        }
        guard config.reasoningEffort == .auto else {
            return config.reasoningEffort
        }

        // Determine if we are inside an active tool loop (assistant tool calls / tool results after last genuine user prompt).
        let lastGenuineUserIndex = messages.lastIndex { msg in
            guard msg.role == .user else { return false }
            return !msg.blocks.contains { block in
                if case .toolResult = block { return true }
                return false
            }
        }

        let isInToolLoop: Bool
        if let idx = lastGenuineUserIndex {
            isInToolLoop = messages[(idx + 1)...].contains { msg in
                msg.role == .tool || msg.blocks.contains { block in
                    switch block {
                    case .toolResult, .toolUse: return true
                    default: return false
                    }
                }
            }
        } else {
            isInToolLoop = false
        }

        let latestUserMessage = lastGenuineUserIndex.map { messages[$0] }
        let latestUserText = (latestUserMessage?.displayText ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = latestUserText.lowercased()
        let hasCodeFence = latestUserText.contains("```")
        let hasImages = !(latestUserMessage?.imageBlocks.isEmpty ?? true)

        let complexSignals = [
            "crash", "stack trace", "stacktrace", "backtrace", "exception",
            "sigsegv", "sigabrt", "exc_bad_access", "thread 0 crashed",
            "dyld", "mach-o", "arm64", "disassembl", "reverse engineer", "decompile",
            "binary patch", "swizzle", "architect", "redesign", "refactor", "migrate",
            "multi-file", "across all", "security audit", "race condition", "deadlock",
            "memory leak", "jetsam", "root cause", "diagnos", "debug",
            "deep dive", "comprehensive", "step by step", "why does", "why is"
        ]
        let hasErrorPattern = lower.contains("fatal error")
            || lower.contains("assertion failed")
            || lower.contains("error:")
            || lower.contains("0x0000")
            || lower.contains("exc_")
        let isComplex = complexSignals.contains(where: { lower.contains($0) })
            || hasErrorPattern
            || latestUserText.count > 900
            || (hasCodeFence && latestUserText.count > 350)

        if isComplex {
            return .high
        }

        let actionSignals = [
            "implement", "create", "build", "compile", "fix", "write", "edit",
            "modify", "update", "inspect", "analyze", "search", "find", "list",
            "install", "run", "execute", "dump", "sign", "compare", "patch",
            "generate", "convert", "parse", "test", "review", "audit", "explain how"
        ]
        let hasActionSignal = actionSignals.contains(where: { lower.contains($0) })

        if !isInToolLoop
            && !hasCodeFence
            && !hasImages
            && !hasActionSignal
            && latestUserText.count < 140 {
            let bare = bareModelName(config.selectedModelID)
            let supportsMinimal = bare == "gpt-5"
                || bare.hasPrefix("gpt-5-")
                || bare.hasPrefix("gpt-5.")
                || bare.hasPrefix("codex-")
            return supportsMinimal ? .minimal : .low
        }

        return .medium
    }

    private static func claudeThinkingConfiguration(
        for modelID: String,
        config: LCAgentProviderConfig,
        messages: [LCAgentMessage]
    ) -> ClaudeThinkingConfiguration? {
        guard config.enableThinking && !config.reasoningEffort.isDisabled else { return nil }
        let lower = modelID.lowercased()

        // Claude 4.6 / 4.7 / 4.8 / 5.x+: native adaptive thinking.
        // In .auto mode, omit output_config.effort so Claude dynamically minimizes thinking tokens.
        if isAnthropicAdaptiveThinkingModel(modelID) {
            let effortString = config.reasoningEffort.anthropicAdaptiveEffort(forModel: modelID)
            let outputConfig: [String: Any]? = effortString.map { ["effort": $0] }
            let maxTokens = max(16_384, min(64_000, config.reasoningEffort.anthropicBudgetTokens + 8_192))
            return ClaudeThinkingConfiguration(
                thinkingPayload: ["type": "adaptive"],
                outputConfig: outputConfig,
                maxTokens: maxTokens,
                betaHeaders: []
            )
        }

        // Legacy Claude 3.7 / 4.0 / 4.1 / 4.5: budgeted extended thinking + interleaved-thinking beta.
        if lower.contains("claude-3-7")
            || lower.contains("claude-3.7")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4") {
            let resolvedEffort = effectiveReasoningEffort(config: config, messages: messages)
            guard !resolvedEffort.isDisabled else { return nil }
            let modelMaxCap = (lower.contains("opus-4") && !lower.contains("4-5") && !lower.contains("4.5"))
                ? 32_000
                : 64_000
            let requestedBudget = max(1_024, resolvedEffort.anthropicBudgetTokens)
            let budget = min(requestedBudget, modelMaxCap - 4_096)
            let maxTokens = min(modelMaxCap, max(16_384, budget + 8_192))
            return ClaudeThinkingConfiguration(
                thinkingPayload: [
                    "type": "enabled",
                    "budget_tokens": budget
                ],
                outputConfig: nil,
                maxTokens: maxTokens,
                betaHeaders: ["interleaved-thinking-2025-05-14"]
            )
        }

        // Unknown/custom model IDs: omit thinking payload to avoid HTTP 400 on proxies/custom gateways.
        return nil
    }

    private static func buildClaudeMessages(
        _ messages: [LCAgentMessage],
        enablePromptCaching: Bool
    ) -> [[String: Any]] {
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
                case .providerReasoning(let provider, let text, let signature, let opaqueData):
                    // Echo Anthropic signed thinking & redacted_thinking verbatim in exact original order before tool_use.
                    if provider == "anthropic_thinking", let sig = signature, !sig.isEmpty {
                        mappedBlocks.append([
                            "type": "thinking",
                            "thinking": text ?? "",
                            "signature": sig
                        ])
                    } else if provider == "anthropic_redacted", let data = opaqueData, !data.isEmpty {
                        mappedBlocks.append([
                            "type": "redacted_thinking",
                            "data": data
                        ])
                    }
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
                                "media_type": sniffBase64ImageMIMEType(imageBase64),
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
                case .image(let dataBase64, let mimeType, let caption):
                    if !dataBase64.isEmpty {
                        let resolvedMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "image/jpeg"
                            : mimeType
                        mappedBlocks.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": resolvedMime,
                                "data": dataBase64
                            ]
                        ])
                    }
                    if let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
                        mappedBlocks.append(["type": "text", "text": caption])
                    }
                }
            }

            appendContent(role: mappedRole, blocks: mappedBlocks)
        }

        // Sliding prompt-cache breakpoints on up to the last two user/tool turns
        // (1 tools + 1 static system + up to 2 user/tool turns <= Anthropic's 4-breakpoint limit),
        // ensuring Turn 2+ of every multi-step tool loop reads the entire prior prefix from cache.
        if enablePromptCaching && !result.isEmpty {
            let userIndices = result.indices.filter { (result[$0]["role"] as? String) == "user" }
            let targetIndices = Array(userIndices.suffix(2))
            for targetIndex in targetIndices {
                guard var blocks = result[targetIndex]["content"] as? [[String: Any]], !blocks.isEmpty else {
                    continue
                }
                if let cacheableIdx = blocks.lastIndex(where: { block in
                    let type = (block["type"] as? String) ?? ""
                    return type != "thinking" && type != "redacted_thinking"
                }) {
                    blocks[cacheableIdx]["cache_control"] = ["type": "ephemeral"]
                    result[targetIndex]["content"] = blocks
                }
            }
        }

        return result
    }

    static let runtimeContextSplitMarker = "\n\n<!-- LIVE_RUNTIME_CONTEXT -->\n\n"

    private static func splitSystemPrompt(_ systemPrompt: String) -> (stablePrefix: String, dynamicSuffix: String?, joinedPlain: String) {
        if let range = systemPrompt.range(of: runtimeContextSplitMarker) {
            let stable = String(systemPrompt[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let dynamic = String(systemPrompt[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            let joined = dynamic.isEmpty ? stable : "\(stable)\n\n\(dynamic)"
            return (
                stablePrefix: stable.isEmpty ? joined : stable,
                dynamicSuffix: dynamic.isEmpty ? nil : dynamic,
                joinedPlain: joined
            )
        }
        return (stablePrefix: systemPrompt, dynamicSuffix: nil, joinedPlain: systemPrompt)
    }

    // MARK: - 2. OpenAI Chat Completions (OpenAI, Azure, OpenRouter, DeepSeek, xAI, Groq, Mistral, Custom)

    private static func bareModelName(_ modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let slash = trimmed.lastIndex(of: "/") {
            return String(trimmed[trimmed.index(after: slash)...])
        }
        return trimmed
    }

    /// OpenAI/Azure o-series & gpt-5* models that use `max_completion_tokens` and `developer` role.
    static func isOpenAINativeReasoningModel(_ modelID: String) -> Bool {
        let bare = bareModelName(modelID)
        return bare == "o1" || bare.hasPrefix("o1-")
            || bare == "o3" || bare.hasPrefix("o3-")
            || bare == "o4" || bare.hasPrefix("o4-")
            || bare == "gpt-5" || bare.hasPrefix("gpt-5-") || bare.hasPrefix("gpt-5.")
            || bare.hasPrefix("codex-")
    }

    /// Broad reasoning model detection across OpenAI-compatible providers.
    static func isOpenAIReasoningModel(_ modelID: String) -> Bool {
        let bare = bareModelName(modelID)
        if isOpenAINativeReasoningModel(modelID) {
            return true
        }
        if bare.hasPrefix("gpt-oss")
            || bare.contains("deepseek-reasoner")
            || bare.contains("deepseek-r1") {
            return true
        }
        if bare.contains("grok-4") && !bare.contains("fast") {
            return true
        }
        if bare.contains("grok-3-mini")
            || bare.contains("qwq")
            || bare.contains("qwen3-thinking")
            || bare.contains("magistral") {
            return true
        }
        return false
    }

    private static func usesOpenAIDeveloperRole(_ modelID: String, provider: LCAgentProviderKind) -> Bool {
        guard provider == .openAI || provider == .azureOpenAI else { return false }
        let bare = bareModelName(modelID)
        if bare == "o1-mini" || bare == "o1-preview" {
            return false
        }
        return isOpenAINativeReasoningModel(modelID)
    }

    private static func supportsOpenAIReasoningEffort(_ modelID: String, provider: LCAgentProviderKind) -> Bool {
        guard provider == .openAI || provider == .azureOpenAI else { return false }
        let bare = bareModelName(modelID)
        if bare == "o1-mini" || bare == "o1-preview" || bare.hasPrefix("gpt-5-chat") {
            return false
        }
        return isOpenAINativeReasoningModel(modelID)
    }

    private static func isReasoningCapableOpenAIModel(_ modelID: String) -> Bool {
        let bare = bareModelName(modelID)
        if bare == "o1-mini" || bare == "o1-preview" || bare.hasPrefix("gpt-5-chat") {
            return false
        }
        return isOpenAINativeReasoningModel(modelID)
    }

    private static func isOpenRouterReasoningCandidate(_ modelID: String) -> Bool {
        let lower = modelID.lowercased()
        if isOpenAIReasoningModel(modelID) {
            return true
        }
        return lower.contains("claude-3-7")
            || lower.contains("claude-3.7")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("gemini-2.5")
            || lower.contains("gemini-3")
            || lower.contains("gemini-4")
            || lower.contains("thinking")
    }

    private static func supportsXAIOrGroqReasoningEffort(_ modelID: String, provider: LCAgentProviderKind) -> Bool {
        let bare = bareModelName(modelID)
        switch provider {
        case .xAI:
            return bare.contains("grok-3-mini")
        case .groq:
            return bare.contains("gpt-oss")
        default:
            return false
        }
    }

    private static func parseBase64DataURL(_ raw: String) -> (dataBase64: String, mimeType: String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("data:image/"), let commaIdx = trimmed.firstIndex(of: ",") {
            let header = String(trimmed[..<commaIdx])
            let payload = String(trimmed[trimmed.index(after: commaIdx)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !payload.isEmpty else { return nil }
            let mimePart = header
                .dropFirst("data:".count)
                .split(separator: ";")
                .first
                .map(String.init)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedMime = (mimePart?.isEmpty == false) ? mimePart! : sniffBase64ImageMIMEType(payload)
            return (dataBase64: payload, mimeType: resolvedMime)
        }
        return nil
    }

    private static func extractBase64Image(from rawItem: Any) -> (dataBase64: String, mimeType: String, caption: String?)? {
        if let str = rawItem as? String {
            if let parsed = parseBase64DataURL(str) {
                return (parsed.dataBase64, parsed.mimeType, nil)
            }
            return nil
        }
        guard let dict = rawItem as? [String: Any] else { return nil }
        let caption = (dict["revised_prompt"] as? String ?? dict["caption"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCaption = (caption?.isEmpty == false) ? caption : nil

        if let imageURLDict = dict["image_url"] as? [String: Any],
           let urlString = imageURLDict["url"] as? String,
           let parsed = parseBase64DataURL(urlString) {
            return (parsed.dataBase64, parsed.mimeType, resolvedCaption)
        }
        if let imageURLString = dict["image_url"] as? String,
           let parsed = parseBase64DataURL(imageURLString) {
            return (parsed.dataBase64, parsed.mimeType, resolvedCaption)
        }
        if let urlString = dict["url"] as? String,
           let parsed = parseBase64DataURL(urlString) {
            return (parsed.dataBase64, parsed.mimeType, resolvedCaption)
        }
        if let b64 = (dict["b64_json"] as? String) ?? (dict["data"] as? String) {
            let cleaned = b64.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                let explicitMime = (dict["mime_type"] as? String) ?? (dict["mimeType"] as? String)
                let mime = (explicitMime?.isEmpty == false) ? explicitMime! : sniffBase64ImageMIMEType(cleaned)
                return (cleaned, mime, resolvedCaption)
            }
        }
        return nil
    }

    private static func isLegacyAzureDeploymentURL(_ url: URL) -> Bool {
        url.path.lowercased().contains("/openai/deployments/")
    }

    private static func streamOpenAIChat(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride?,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil,
        fastFailOnRateLimit: Bool = false
    ) async throws {
        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let credential = try await resolveCredential(config: config, credentialOverride: credentialOverride)
        let endpoint = resolveOpenAIChatURL(baseURL: baseURL, provider: config.activeProvider)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyRequestHeaders(to: &request, config: config, credential: credential, isStreaming: true)

        let modelID = config.selectedModelID
        var body: [String: Any] = [
            "model": modelID,
            "stream": true,
            "messages": buildOpenAIMessages(
                systemPrompt: systemPrompt,
                messages: messages,
                config: config
            )
        ]

        // Request streaming token & cache usage across ALL OpenAI-compatible providers (including custom/proxies/Mistral).
        // If a strict custom gateway rejects `stream_options` with 400/422, we automatically retry once without it below.
        body["stream_options"] = ["include_usage": true]

        // Multi-provider reasoning effort configuration (temperature & top_p intentionally omitted on reasoning models).
        let resolvedEffort = effectiveReasoningEffort(config: config, messages: messages)
        if supportsOpenAIReasoningEffort(modelID, provider: config.activeProvider) {
            if let wireEffort = resolvedEffort.openAIWireValue(forModel: modelID, isResponsesAPI: false) {
                body["reasoning_effort"] = wireEffort
            }
        } else if config.activeProvider == .openRouter && isOpenRouterReasoningCandidate(modelID) {
            if !config.enableThinking || config.reasoningEffort.isDisabled {
                body["reasoning"] = ["enabled": false]
            } else if config.reasoningEffort == .auto {
                body["reasoning"] = ["enabled": true]
            } else if let wireEffort = config.reasoningEffort.openRouterWireEffort() {
                body["reasoning"] = ["effort": wireEffort]
            }
        } else if supportsXAIOrGroqReasoningEffort(modelID, provider: config.activeProvider) {
            if !resolvedEffort.isDisabled {
                let clamped: String
                switch resolvedEffort {
                case .minimal, .low:
                    clamped = "low"
                case .auto, .medium:
                    clamped = "medium"
                case .high, .xhigh, .max:
                    clamped = "high"
                case .off:
                    clamped = "low"
                }
                body["reasoning_effort"] = clamped
            }
        }

        // OpenRouter native inline image generation models require modalities: ["image", "text"].
        if config.activeProvider == .openRouter && isImageGenerationModelID(modelID) {
            body["modalities"] = ["image", "text"]
        }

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
        let preparedRequest = request

        var bodyWithoutStreamOptions = body
        bodyWithoutStreamOptions.removeValue(forKey: "stream_options")
        var fallbackRequest = request
        fallbackRequest.httpBody = try? serializeJSON(bodyWithoutStreamOptions)
        let preparedFallbackRequest = fallbackRequest

        try await executeWithStreamRetry(
            continuation: continuation,
            outerTracker: outerTracker,
            fastFailOnRateLimit: fastFailOnRateLimit
        ) { deltaTracker in
            let bytes: URLSession.AsyncBytes
            do {
                let opened = try await RetryingBackend.openStreamOnce(
                    for: preparedRequest,
                    provider: config.activeProvider
                )
                bytes = opened.0
            } catch let err as LCAgentError {
                if case .httpError(let code, let detail) = err,
                   (code == 400 || code == 422),
                   detail.lowercased().contains("stream_options") || detail.lowercased().contains("include_usage"),
                   preparedFallbackRequest.httpBody != nil {
                    let opened = try await RetryingBackend.openStreamOnce(
                        for: preparedFallbackRequest,
                        provider: config.activeProvider
                    )
                    bytes = opened.0
                } else {
                    throw err
                }
            }

            struct PendingOpenAIToolCall {
                var id: String
                var name: String
                var arguments: String
                var announced: Bool
            }

            var textBuffer = ""
            var thinkingBuffer = ""
            var openRouterReasoningDetails: [[String: Any]] = []
            var generatedImages: [(dataBase64: String, mimeType: String, caption: String?)] = []
            var seenImageFingerprints: Set<String> = []
            var toolCallsByIndex: [Int: PendingOpenAIToolCall] = [:]
            var usage = LCAgentTokenUsage()
            var stopReason = "stop"
            var didEmitCompleted = false

            func appendGeneratedImages(from rawImages: [Any]) {
                for raw in rawImages {
                    if let extracted = extractBase64Image(from: raw) {
                        let fingerprint = "\(extracted.dataBase64.count):\(extracted.dataBase64.prefix(64)):\(extracted.dataBase64.suffix(32))"
                        if seenImageFingerprints.insert(fingerprint).inserted {
                            generatedImages.append(extracted)
                            deltaTracker.markVisibleDelta()
                        }
                    }
                }
            }

            func finalizeTurn() {
                guard !didEmitCompleted else { return }
                didEmitCompleted = true
                var blocks: [LCAgentContentBlock] = []
                if config.activeProvider == .openRouter && !openRouterReasoningDetails.isEmpty {
                    let serializedDetails = serializeCompactJSONString(openRouterReasoningDetails)
                    blocks.append(
                        .providerReasoning(
                            provider: "openrouter_details",
                            text: thinkingBuffer.isEmpty ? nil : thinkingBuffer,
                            signature: nil,
                            opaqueData: serializedDetails
                        )
                    )
                } else if config.activeProvider == .deepSeek && !thinkingBuffer.isEmpty {
                    blocks.append(
                        .providerReasoning(
                            provider: "deepseek_reasoning",
                            text: thinkingBuffer,
                            signature: nil,
                            opaqueData: nil
                        )
                    )
                } else if !thinkingBuffer.isEmpty {
                    blocks.append(.thinking(thinkingBuffer))
                }
                if !textBuffer.isEmpty {
                    blocks.append(.text(textBuffer))
                }
                for image in generatedImages {
                    blocks.append(
                        .image(
                            dataBase64: image.dataBase64,
                            mimeType: image.mimeType,
                            caption: image.caption
                        )
                    )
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
                    let mappedCode = inferOpenAISSEErrorCode(errorDict: errorDict)
                    throw classifyProviderError(
                        statusCode: mappedCode,
                        body: data,
                        provider: config.activeProvider
                    )
                }

                // Support top-level usage AND Groq's `x_groq.usage` fallback, even on `choices: []` final usage chunks.
                let rawUsage = (json["usage"] as? [String: Any])
                    ?? ((json["x_groq"] as? [String: Any])?["usage"] as? [String: Any])
                if let rawUsage {
                    applyOpenAIChatUsage(rawUsage, to: &usage)
                }

                guard let choices = json["choices"] as? [[String: Any]],
                      let choice = choices.first else {
                    return
                }

                if let finishReason = choice["finish_reason"] as? String, !finishReason.isEmpty {
                    stopReason = finishReason
                }

                // Some OpenRouter/OpenAI-compatible gateways return images on `choice["message"]["images"]`.
                if let messageDict = choice["message"] as? [String: Any],
                   let messageImages = messageDict["images"] as? [Any], !messageImages.isEmpty {
                    appendGeneratedImages(from: messageImages)
                }

                guard let delta = choice["delta"] as? [String: Any] else { return }

                if let deltaImages = delta["images"] as? [Any], !deltaImages.isEmpty {
                    appendGeneratedImages(from: deltaImages)
                }

                var emittedReasoningThisChunk = false
                if let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String),
                   !reasoning.isEmpty {
                    thinkingBuffer.append(reasoning)
                    emittedReasoningThisChunk = true
                    deltaTracker.markVisibleDelta()
                    continuation.yield(.thinkingDelta(reasoning))
                }

                if let details = delta["reasoning_details"] as? [[String: Any]], !details.isEmpty {
                    let detailTextDelta = mergeOpenRouterReasoningDetails(details, into: &openRouterReasoningDetails)
                    if !emittedReasoningThisChunk && !detailTextDelta.isEmpty {
                        thinkingBuffer.append(detailTextDelta)
                        deltaTracker.markVisibleDelta()
                        continuation.yield(.thinkingDelta(detailTextDelta))
                    }
                }

                if let content = delta["content"] as? String, !content.isEmpty {
                    textBuffer.append(content)
                    deltaTracker.markVisibleDelta()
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
                            deltaTracker.markVisibleDelta()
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
    }

    private static func inferOpenAISSEErrorCode(errorDict: [String: Any]) -> Int {
        if let numericCode = intValue(errorDict["code"]), (400...599).contains(numericCode) {
            return numericCode
        }
        let codeString = (errorDict["code"] as? String)?.lowercased() ?? ""
        let typeString = (errorDict["type"] as? String)?.lowercased() ?? ""
        if codeString.contains("rate_limit") || typeString.contains("rate_limit") {
            return 429
        }
        if codeString.contains("overload") || typeString.contains("overload") {
            return 529
        }
        if codeString.contains("server_error") || typeString.contains("server_error") {
            return 503
        }
        if codeString.contains("context_length") || typeString.contains("invalid_request") {
            return 400
        }
        if codeString.contains("authentication") || typeString.contains("authentication") {
            return 401
        }
        return 500
    }

    private static func applyOpenAIChatUsage(_ rawUsage: [String: Any], to usage: inout LCAgentTokenUsage) {
        let promptTokens = intValue(rawUsage["prompt_tokens"])
        let rawInputTokens = intValue(rawUsage["input_tokens"])
        let cacheReadInput = intValue(rawUsage["cache_read_input_tokens"])
        let cacheCreationInput = intValue(rawUsage["cache_creation_input_tokens"])

        if let promptTokens {
            usage.inputTokens = promptTokens
        } else if let rawInputTokens {
            if cacheReadInput != nil || cacheCreationInput != nil {
                usage.inputTokens = rawInputTokens + (cacheReadInput ?? 0) + (cacheCreationInput ?? 0)
            } else {
                usage.inputTokens = rawInputTokens
            }
        }
        if let completionTokens = intValue(rawUsage["completion_tokens"]) ?? intValue(rawUsage["output_tokens"]) {
            usage.outputTokens = completionTokens
        }
        let details = rawUsage["prompt_tokens_details"] as? [String: Any]
            ?? rawUsage["input_tokens_details"] as? [String: Any]
        if let cached = intValue(details?["cached_tokens"]) {
            usage.cachedTokens = cached
            usage.cacheReadTokens = cached
        } else if let cacheHit = intValue(rawUsage["prompt_cache_hit_tokens"]) {
            usage.cachedTokens = cacheHit
            usage.cacheReadTokens = cacheHit
        } else if let cacheReadInput {
            usage.cachedTokens = cacheReadInput
            usage.cacheReadTokens = cacheReadInput
        }
        if let cacheWrite = intValue(details?["cache_write_tokens"]) ?? cacheCreationInput {
            usage.cacheWriteTokens = cacheWrite
        }
        if let completionDetails = rawUsage["completion_tokens_details"] as? [String: Any],
           let reasoningTokens = intValue(completionDetails["reasoning_tokens"]) {
            usage.reasoningTokens = reasoningTokens
        }
        if let cost = doubleValue(rawUsage["cost"]) {
            usage.costUSD = cost
        }
    }

    private static func mergeOpenRouterReasoningDetails(
        _ incoming: [[String: Any]],
        into accumulated: inout [[String: Any]]
    ) -> String {
        var streamedText = ""

        for item in incoming {
            let type = (item["type"] as? String) ?? ""
            let itemIndex = intValue(item["index"])
            let itemID = item["id"] as? String

            if let textDelta = item["text"] as? String, !textDelta.isEmpty {
                streamedText.append(textDelta)
            } else if let summaryDelta = item["summary"] as? String, !summaryDelta.isEmpty {
                streamedText.append(summaryDelta)
            }

            let existingIdx = accumulated.lastIndex { existing in
                guard (existing["type"] as? String) == type else { return false }
                if let itemID, !itemID.isEmpty, let existingID = existing["id"] as? String, !existingID.isEmpty {
                    return existingID == itemID
                }
                if let itemIndex, let existingIndex = intValue(existing["index"]) {
                    return existingIndex == itemIndex
                }
                return false
            }

            if let existingIdx {
                var merged = accumulated[existingIdx]
                if type == "reasoning.text" {
                    if let deltaText = item["text"] as? String, !deltaText.isEmpty {
                        merged["text"] = ((merged["text"] as? String) ?? "") + deltaText
                    }
                    if let deltaSig = item["signature"] as? String, !deltaSig.isEmpty {
                        merged["signature"] = ((merged["signature"] as? String) ?? "") + deltaSig
                    }
                } else if type == "reasoning.summary" {
                    if let deltaSummary = item["summary"] as? String, !deltaSummary.isEmpty {
                        merged["summary"] = ((merged["summary"] as? String) ?? "") + deltaSummary
                    }
                } else if type == "reasoning.encrypted" {
                    if let encrypted = item["data"] as? String, !encrypted.isEmpty {
                        merged["data"] = encrypted
                    }
                }
                for (key, value) in item where merged[key] == nil {
                    merged[key] = value
                }
                accumulated[existingIdx] = merged
            } else {
                accumulated.append(item)
            }
        }

        return streamedText
    }

    private static func buildOpenAIMessages(
        systemPrompt: String,
        messages: [LCAgentMessage],
        config: LCAgentProviderConfig
    ) -> [[String: Any]] {
        var result: [[String: Any]] = []

        let useOpenRouterClaudeCaching = config.activeProvider == .openRouter
            && config.enableAnthropicPromptCaching
            && bareModelName(config.selectedModelID).contains("claude")

        if !systemPrompt.isEmpty {
            let systemRole = usesOpenAIDeveloperRole(config.selectedModelID, provider: config.activeProvider)
                ? "developer"
                : "system"
            let parts = splitSystemPrompt(systemPrompt)
            if useOpenRouterClaudeCaching {
                var contentBlocks: [[String: Any]] = [
                    [
                        "type": "text",
                        "text": parts.stablePrefix,
                        "cache_control": ["type": "ephemeral"]
                    ]
                ]
                if let dynamicSuffix = parts.dynamicSuffix {
                    contentBlocks.append(["type": "text", "text": dynamicSuffix])
                }
                result.append([
                    "role": systemRole,
                    "content": contentBlocks
                ])
            } else {
                result.append([
                    "role": systemRole,
                    "content": parts.joinedPlain
                ])
            }
        }

        // For DeepSeek multi-step tool loops, find the index of the LAST genuine user message.
        // Assistant messages AFTER this index are in the active tool loop and must echo `reasoning_content`;
        // older completed turns must omit `reasoning_content`.
        let lastUserTurnIndex = messages.lastIndex { msg in
            guard msg.role == .user else { return false }
            return !msg.blocks.contains { block in
                if case .toolResult = block { return true }
                return false
            }
        }

        for (messageIndex, message) in messages.enumerated() {
            var toolResults: [LCAgentToolResultPayload] = []
            var toolCalls: [LCAgentToolCall] = []
            var deepSeekReasoningText: String? = nil
            var openRouterReasoningDetailsJSON: String? = nil

            for block in message.blocks {
                switch block {
                case .toolResult(let payload):
                    toolResults.append(payload)
                case .toolUse(let call):
                    toolCalls.append(call)
                case .thinking(let thought):
                    if !thought.isEmpty && deepSeekReasoningText == nil {
                        deepSeekReasoningText = thought
                    }
                case .providerReasoning(let provider, let text, _, let opaqueData):
                    if provider == "deepseek_reasoning", let text {
                        deepSeekReasoningText = text
                    } else if provider == "openrouter_details", let opaqueData, !opaqueData.isEmpty {
                        openRouterReasoningDetailsJSON = opaqueData
                    }
                case .text, .image:
                    break
                }
            }

            let textContent = message.plainText
            let directImages = message.imageBlocks.filter { !$0.dataBase64.isEmpty }

            if !toolResults.isEmpty {
                var trailingImages: [(name: String, mimeType: String, base64: String, caption: String?)] = []

                for toolResult in toolResults {
                    let body = toolResult.isError ? "Error: \(toolResult.content)" : toolResult.content
                    result.append([
                        "role": "tool",
                        "tool_call_id": toolResult.toolUseId,
                        "content": body
                    ])
                    if let imageBase64 = toolResult.imageBase64, !imageBase64.isEmpty {
                        trailingImages.append((name: toolResult.name, mimeType: sniffBase64ImageMIMEType(imageBase64), base64: imageBase64, caption: nil))
                    }
                }
                for image in directImages {
                    let resolvedMime = image.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "image/jpeg" : image.mimeType
                    trailingImages.append((name: "attachment", mimeType: resolvedMime, base64: image.dataBase64, caption: image.caption))
                }

                // Extract tool-result / attached images into a trailing `role: user` multimodal image_url message.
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
                            if let imgCaption = image.caption?.trimmingCharacters(in: .whitespacesAndNewlines), !imgCaption.isEmpty {
                                parts.append(["type": "text", "text": imgCaption])
                            }
                            parts.append([
                                "type": "image_url",
                                "image_url": [
                                    "url": "data:\(image.mimeType);base64,\(image.base64)"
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
                    let emptyContentValue: Any = (config.activeProvider == .mistral) ? "" : NSNull()
                    entry["content"] = textContent.isEmpty ? emptyContentValue : textContent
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

                if config.activeProvider == .deepSeek {
                    let isInsideActiveToolLoop = lastUserTurnIndex.map { messageIndex > $0 } ?? true
                    if isInsideActiveToolLoop {
                        if !toolCalls.isEmpty {
                            if let reasoningText = deepSeekReasoningText {
                                entry["reasoning_content"] = reasoningText
                            } else if config.enableThinking || isOpenAIReasoningModel(config.selectedModelID) {
                                entry["reasoning_content"] = ""
                            }
                        } else if let reasoningText = deepSeekReasoningText, !reasoningText.isEmpty {
                            entry["reasoning_content"] = reasoningText
                        }
                    }
                }

                if config.activeProvider == .openRouter,
                   let detailsJSON = openRouterReasoningDetailsJSON,
                   let parsedDetails = parseJSONArray(detailsJSON),
                   !parsedDetails.isEmpty {
                    entry["reasoning_details"] = parsedDetails
                }

                result.append(entry)
            } else if !directImages.isEmpty {
                var parts: [[String: Any]] = []
                for block in message.blocks {
                    switch block {
                    case .text(let text) where !text.isEmpty:
                        parts.append(["type": "text", "text": text])
                    case .image(let dataBase64, let mimeType, let caption) where !dataBase64.isEmpty:
                        let resolvedMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "image/jpeg" : mimeType
                        if let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
                            parts.append(["type": "text", "text": caption])
                        }
                        parts.append([
                            "type": "image_url",
                            "image_url": [
                                "url": "data:\(resolvedMime);base64,\(dataBase64)"
                            ]
                        ])
                    case .text, .thinking, .toolUse, .toolResult, .image, .providerReasoning:
                        break
                    }
                }
                result.append([
                    "role": "user",
                    "content": parts
                ])
            } else {
                result.append([
                    "role": "user",
                    "content": textContent
                ])
            }
        }

        if useOpenRouterClaudeCaching {
            let cacheableIndices = result.indices.filter { idx in
                let role = (result[idx]["role"] as? String) ?? ""
                return role == "user" || role == "tool"
            }
            for targetIndex in cacheableIndices.suffix(2) {
                if var parts = result[targetIndex]["content"] as? [[String: Any]], !parts.isEmpty {
                    parts[parts.count - 1]["cache_control"] = ["type": "ephemeral"]
                    result[targetIndex]["content"] = parts
                } else if let text = result[targetIndex]["content"] as? String, !text.isEmpty {
                    result[targetIndex]["content"] = [
                        [
                            "type": "text",
                            "text": text,
                            "cache_control": ["type": "ephemeral"]
                        ]
                    ]
                }
            }
        }

        return result
    }

    // MARK: - 2b. OpenAI Responses API (POST /v1/responses)

    private static func streamOpenAIResponses(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride?,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil,
        fastFailOnRateLimit: Bool = false
    ) async throws {
        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let credential = try await resolveCredential(config: config, credentialOverride: credentialOverride)
        let endpoint = resolveOpenAIResponsesURL(from: baseURL, provider: config.activeProvider)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyRequestHeaders(to: &request, config: config, credential: credential, isStreaming: true)

        let modelID = config.selectedModelID
        var body: [String: Any] = [
            "model": modelID,
            "stream": true,
            "store": false,
            "include": ["reasoning.encrypted_content"],
            "input": buildOpenAIResponsesInput(messages)
        ]

        if !systemPrompt.isEmpty {
            body["instructions"] = splitSystemPrompt(systemPrompt).joinedPlain
        }

        let resolvedEffort = effectiveReasoningEffort(config: config, messages: messages)
        if isReasoningCapableOpenAIModel(modelID) {
            if resolvedEffort.isDisabled {
                if let wireEffort = resolvedEffort.openAIWireValue(forModel: modelID, isResponsesAPI: true) {
                    body["reasoning"] = [
                        "effort": wireEffort
                    ]
                }
            } else if let wireEffort = resolvedEffort.openAIWireValue(forModel: modelID, isResponsesAPI: true) {
                body["reasoning"] = [
                    "effort": wireEffort,
                    "summary": "auto"
                ]
            }
        }

        if !tools.isEmpty {
            body["tools"] = tools.map { tool -> [String: Any] in
                [
                    "type": "function",
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": tool.inputSchema.mapValues { $0.toFoundationObject() }
                ]
            }
        }

        request.httpBody = try serializeJSON(body)
        let preparedRequest = request

        try await executeWithStreamRetry(
            continuation: continuation,
            outerTracker: outerTracker,
            fastFailOnRateLimit: fastFailOnRateLimit
        ) { deltaTracker in
            let (bytes, _) = try await RetryingBackend.openStreamOnce(
                for: preparedRequest,
                provider: config.activeProvider
            )

            struct PendingResponsesFunctionCall {
                var itemID: String
                var callID: String
                var name: String
                var arguments: String
                var announced: Bool
            }

            enum ResponsesOutputSlot {
                case reasoning(summaryText: String, rawItemJSON: String?)
                case messageText(String)
                case functionCall(PendingResponsesFunctionCall)
                case image(dataBase64: String, mimeType: String, caption: String?)
            }

            var slotsByOutputIndex: [Int: ResponsesOutputSlot] = [:]
            var outputIndexByItemID: [String: Int] = [:]
            var usage = LCAgentTokenUsage()
            var stopReason = "completed"
            var didEmitCompleted = false

            func extractReasoningSummary(from item: [String: Any]) -> String {
                guard let summaryParts = item["summary"] as? [[String: Any]] else { return "" }
                return summaryParts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            }

            func extractMessageText(from item: [String: Any]) -> String {
                guard let contentParts = item["content"] as? [[String: Any]] else { return "" }
                return contentParts.compactMap { part -> String? in
                    if let text = part["text"] as? String {
                        return text
                    }
                    return nil
                }.joined()
            }

            func applyResponsesUsage(_ rawUsage: [String: Any]) {
                if let input = intValue(rawUsage["input_tokens"]) {
                    usage.inputTokens = input
                }
                if let output = intValue(rawUsage["output_tokens"]) {
                    usage.outputTokens = output
                }
                if let inputDetails = rawUsage["input_tokens_details"] as? [String: Any],
                   let cached = intValue(inputDetails["cached_tokens"]) {
                    usage.cachedTokens = cached
                    usage.cacheReadTokens = cached
                }
                if let outputDetails = rawUsage["output_tokens_details"] as? [String: Any],
                   let reasoning = intValue(outputDetails["reasoning_tokens"]) {
                    usage.reasoningTokens = reasoning
                }
            }

            func locateOutputIndex(from json: [String: Any], preferredSlotKind: String) -> Int {
                if let explicit = intValue(json["output_index"]) {
                    return explicit
                }
                if let itemID = json["item_id"] as? String, let mapped = outputIndexByItemID[itemID] {
                    return mapped
                }
                if preferredSlotKind == "message" {
                    if let existing = slotsByOutputIndex.keys.sorted().last(where: { idx in
                        if case .messageText = slotsByOutputIndex[idx] { return true }
                        return false
                    }) {
                        return existing
                    }
                } else if preferredSlotKind == "reasoning" {
                    if let existing = slotsByOutputIndex.keys.sorted().last(where: { idx in
                        if case .reasoning = slotsByOutputIndex[idx] { return true }
                        return false
                    }) {
                        return existing
                    }
                }
                return (slotsByOutputIndex.keys.max() ?? -1) + 1
            }

            func finalizeTurn() {
                guard !didEmitCompleted else { return }
                didEmitCompleted = true

                var blocks: [LCAgentContentBlock] = []
                var sawFunctionCall = false
                for index in slotsByOutputIndex.keys.sorted() {
                    guard let slot = slotsByOutputIndex[index] else { continue }
                    switch slot {
                    case .reasoning(let summaryText, let rawItemJSON):
                        if let rawItemJSON, !rawItemJSON.isEmpty {
                            blocks.append(
                                .providerReasoning(
                                    provider: "openai_responses",
                                    text: summaryText.isEmpty ? nil : summaryText,
                                    signature: nil,
                                    opaqueData: rawItemJSON
                                )
                            )
                        } else if !summaryText.isEmpty {
                            blocks.append(.thinking(summaryText))
                        }
                    case .messageText(let text):
                        if !text.isEmpty {
                            blocks.append(.text(text))
                        }
                    case .functionCall(let call):
                        sawFunctionCall = true
                        let trimmedArgs = call.arguments.trimmingCharacters(in: .whitespacesAndNewlines)
                        blocks.append(
                            .toolUse(
                                LCAgentToolCall(
                                    id: call.callID,
                                    name: call.name,
                                    inputJSON: trimmedArgs.isEmpty ? "{}" : trimmedArgs
                                )
                            )
                        )
                    case .image(let dataBase64, let mimeType, let caption):
                        if !dataBase64.isEmpty {
                            blocks.append(.image(dataBase64: dataBase64, mimeType: mimeType, caption: caption))
                        }
                    }
                }
                if sawFunctionCall && stopReason == "completed" {
                    stopReason = "tool_calls"
                }
                continuation.yield(.completedTurn(blocks: blocks, usage: usage, stopReason: stopReason))
            }

            try await streamSSEEvents(from: bytes) { eventName, data in
                guard !data.isEmpty, data != "[DONE]" else { return }
                guard let json = parseJSONObject(data) else { return }

                let eventType = (json["type"] as? String) ?? eventName ?? ""
                switch eventType {
                case "response.output_item.added":
                    guard let item = json["item"] as? [String: Any],
                          let itemType = item["type"] as? String else {
                        return
                    }
                    let outputIndex = intValue(json["output_index"]) ?? ((slotsByOutputIndex.keys.max() ?? -1) + 1)
                    let itemID = (item["id"] as? String) ?? ""
                    if !itemID.isEmpty {
                        outputIndexByItemID[itemID] = outputIndex
                    }

                    switch itemType {
                    case "reasoning":
                        let initialSummary = extractReasoningSummary(from: item)
                        slotsByOutputIndex[outputIndex] = .reasoning(summaryText: initialSummary, rawItemJSON: nil)
                        if !initialSummary.isEmpty {
                            deltaTracker.markVisibleDelta()
                            continuation.yield(.thinkingDelta(initialSummary))
                        }
                    case "message":
                        let initialText = extractMessageText(from: item)
                        slotsByOutputIndex[outputIndex] = .messageText(initialText)
                        if !initialText.isEmpty {
                            deltaTracker.markVisibleDelta()
                            continuation.yield(.textDelta(initialText))
                        }
                    case "function_call":
                        let rawCallID = (item["call_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let callID = (rawCallID?.isEmpty == false)
                            ? rawCallID!
                            : (itemID.isEmpty ? "call_\(UUID().uuidString.prefix(12))" : itemID)
                        let name = (item["name"] as? String) ?? ""
                        let args = (item["arguments"] as? String) ?? ""
                        var pending = PendingResponsesFunctionCall(
                            itemID: itemID,
                            callID: callID,
                            name: name,
                            arguments: args,
                            announced: false
                        )
                        if !name.isEmpty {
                            pending.announced = true
                            deltaTracker.markVisibleDelta()
                            continuation.yield(.toolInputDelta(id: callID, name: name, partialJSON: args))
                        }
                        slotsByOutputIndex[outputIndex] = .functionCall(pending)
                    case "image_generation_call":
                        if let rawResult = (item["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !rawResult.isEmpty {
                            let parsed = parseBase64DataURL(rawResult)
                            let b64 = parsed?.dataBase64 ?? rawResult
                            let mime = parsed?.mimeType ?? sniffBase64ImageMIMEType(b64)
                            let revised = (item["revised_prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            slotsByOutputIndex[outputIndex] = .image(
                                dataBase64: b64,
                                mimeType: mime,
                                caption: (revised?.isEmpty == false) ? revised : nil
                            )
                            deltaTracker.markVisibleDelta()
                        }
                    default:
                        break
                    }

                case "response.output_text.delta":
                    if let delta = json["delta"] as? String, !delta.isEmpty {
                        let outputIndex = locateOutputIndex(from: json, preferredSlotKind: "message")
                        if case .messageText(let existing) = slotsByOutputIndex[outputIndex] {
                            slotsByOutputIndex[outputIndex] = .messageText(existing + delta)
                        } else {
                            slotsByOutputIndex[outputIndex] = .messageText(delta)
                        }
                        deltaTracker.markVisibleDelta()
                        continuation.yield(.textDelta(delta))
                    }

                case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
                    if let delta = json["delta"] as? String, !delta.isEmpty {
                        let outputIndex = locateOutputIndex(from: json, preferredSlotKind: "reasoning")
                        if case .reasoning(let existingSummary, let rawJSON) = slotsByOutputIndex[outputIndex] {
                            slotsByOutputIndex[outputIndex] = .reasoning(
                                summaryText: existingSummary + delta,
                                rawItemJSON: rawJSON
                            )
                        } else {
                            slotsByOutputIndex[outputIndex] = .reasoning(summaryText: delta, rawItemJSON: nil)
                        }
                        deltaTracker.markVisibleDelta()
                        continuation.yield(.thinkingDelta(delta))
                    }

                case "response.function_call_arguments.delta":
                    if let delta = json["delta"] as? String {
                        let outputIndex = locateOutputIndex(from: json, preferredSlotKind: "function_call")
                        if case .functionCall(var pending) = slotsByOutputIndex[outputIndex] {
                            pending.arguments.append(delta)
                            slotsByOutputIndex[outputIndex] = .functionCall(pending)
                            if !delta.isEmpty {
                                deltaTracker.markVisibleDelta()
                                continuation.yield(
                                    .toolInputDelta(
                                        id: pending.callID,
                                        name: pending.name,
                                        partialJSON: delta
                                    )
                                )
                            }
                        }
                    }

                case "response.function_call_arguments.done":
                    if let finalArgs = json["arguments"] as? String {
                        let outputIndex = locateOutputIndex(from: json, preferredSlotKind: "function_call")
                        if case .functionCall(var pending) = slotsByOutputIndex[outputIndex] {
                            if pending.arguments.isEmpty && !finalArgs.isEmpty {
                                pending.arguments = finalArgs
                                deltaTracker.markVisibleDelta()
                                continuation.yield(
                                    .toolInputDelta(
                                        id: pending.callID,
                                        name: pending.name,
                                        partialJSON: finalArgs
                                    )
                                )
                            }
                            slotsByOutputIndex[outputIndex] = .functionCall(pending)
                        }
                    }

                case "response.output_item.done":
                    guard let item = json["item"] as? [String: Any],
                          let itemType = item["type"] as? String else {
                        return
                    }
                    let itemID = (item["id"] as? String) ?? ""
                    let outputIndex = intValue(json["output_index"])
                        ?? (!itemID.isEmpty ? outputIndexByItemID[itemID] : nil)
                        ?? ((slotsByOutputIndex.keys.max() ?? -1) + 1)
                    if !itemID.isEmpty {
                        outputIndexByItemID[itemID] = outputIndex
                    }

                    switch itemType {
                    case "reasoning":
                        let fullRawJSON = serializeCompactJSONString(item)
                        let doneSummary = extractReasoningSummary(from: item)
                        if case .reasoning(let existingSummary, _) = slotsByOutputIndex[outputIndex] {
                            let resolvedSummary = existingSummary.isEmpty ? doneSummary : existingSummary
                            slotsByOutputIndex[outputIndex] = .reasoning(
                                summaryText: resolvedSummary,
                                rawItemJSON: fullRawJSON
                            )
                        } else {
                            slotsByOutputIndex[outputIndex] = .reasoning(
                                summaryText: doneSummary,
                                rawItemJSON: fullRawJSON
                            )
                        }
                    case "message":
                        let doneText = extractMessageText(from: item)
                        if case .messageText(let existingText) = slotsByOutputIndex[outputIndex] {
                            if existingText.isEmpty && !doneText.isEmpty {
                                slotsByOutputIndex[outputIndex] = .messageText(doneText)
                                deltaTracker.markVisibleDelta()
                                continuation.yield(.textDelta(doneText))
                            }
                        } else if !doneText.isEmpty {
                            slotsByOutputIndex[outputIndex] = .messageText(doneText)
                            deltaTracker.markVisibleDelta()
                            continuation.yield(.textDelta(doneText))
                        }
                    case "function_call":
                        let rawCallID = (item["call_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let resolvedCallID = (rawCallID?.isEmpty == false)
                            ? rawCallID!
                            : (itemID.isEmpty ? "call_\(UUID().uuidString.prefix(12))" : itemID)
                        let resolvedName = (item["name"] as? String) ?? ""
                        let resolvedArgs = (item["arguments"] as? String) ?? ""

                        if case .functionCall(var existing) = slotsByOutputIndex[outputIndex] {
                            if !resolvedCallID.isEmpty { existing.callID = resolvedCallID }
                            if !resolvedName.isEmpty { existing.name = resolvedName }
                            if existing.arguments.isEmpty && !resolvedArgs.isEmpty {
                                existing.arguments = resolvedArgs
                            }
                            if !existing.announced && !existing.name.isEmpty {
                                existing.announced = true
                                deltaTracker.markVisibleDelta()
                                continuation.yield(
                                    .toolInputDelta(
                                        id: existing.callID,
                                        name: existing.name,
                                        partialJSON: existing.arguments
                                    )
                                )
                            }
                            slotsByOutputIndex[outputIndex] = .functionCall(existing)
                        } else {
                            let pending = PendingResponsesFunctionCall(
                                itemID: itemID,
                                callID: resolvedCallID,
                                name: resolvedName,
                                arguments: resolvedArgs,
                                announced: !resolvedName.isEmpty
                            )
                            if !resolvedName.isEmpty {
                                deltaTracker.markVisibleDelta()
                                continuation.yield(
                                    .toolInputDelta(
                                        id: resolvedCallID,
                                        name: resolvedName,
                                        partialJSON: resolvedArgs
                                    )
                                )
                            }
                            slotsByOutputIndex[outputIndex] = .functionCall(pending)
                        }
                    case "image_generation_call":
                        if let rawResult = (item["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !rawResult.isEmpty {
                            let parsed = parseBase64DataURL(rawResult)
                            let b64 = parsed?.dataBase64 ?? rawResult
                            let mime = parsed?.mimeType ?? "image/png"
                            let revised = (item["revised_prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                            slotsByOutputIndex[outputIndex] = .image(
                                dataBase64: b64,
                                mimeType: mime,
                                caption: (revised?.isEmpty == false) ? revised : nil
                            )
                            deltaTracker.markVisibleDelta()
                        }
                    default:
                        break
                    }

                case "response.completed":
                    if let responseObj = json["response"] as? [String: Any] {
                        if let rawUsage = responseObj["usage"] as? [String: Any] {
                            applyResponsesUsage(rawUsage)
                        }
                        if let status = responseObj["status"] as? String, !status.isEmpty {
                            stopReason = status
                        }
                        // Fallback if no output items were streamed via deltas.
                        if slotsByOutputIndex.isEmpty,
                           let outputs = responseObj["output"] as? [[String: Any]] {
                            for (idx, item) in outputs.enumerated() {
                                let itemType = (item["type"] as? String) ?? ""
                                switch itemType {
                                case "reasoning":
                                    slotsByOutputIndex[idx] = .reasoning(
                                        summaryText: extractReasoningSummary(from: item),
                                        rawItemJSON: serializeCompactJSONString(item)
                                    )
                                case "message":
                                    let text = extractMessageText(from: item)
                                    if !text.isEmpty {
                                        slotsByOutputIndex[idx] = .messageText(text)
                                        deltaTracker.markVisibleDelta()
                                        continuation.yield(.textDelta(text))
                                    }
                                case "function_call":
                                    let callID = (item["call_id"] as? String) ?? (item["id"] as? String) ?? "call_\(idx)"
                                    let name = (item["name"] as? String) ?? ""
                                    let args = (item["arguments"] as? String) ?? "{}"
                                    slotsByOutputIndex[idx] = .functionCall(
                                        PendingResponsesFunctionCall(
                                            itemID: (item["id"] as? String) ?? "",
                                            callID: callID,
                                            name: name,
                                            arguments: args,
                                            announced: true
                                        )
                                    )
                                    if !name.isEmpty {
                                        deltaTracker.markVisibleDelta()
                                        continuation.yield(.toolInputDelta(id: callID, name: name, partialJSON: args))
                                    }
                                case "image_generation_call":
                                    if let rawResult = (item["result"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                                       !rawResult.isEmpty {
                                        let parsed = parseBase64DataURL(rawResult)
                                        let b64 = parsed?.dataBase64 ?? rawResult
                                        let mime = parsed?.mimeType ?? "image/png"
                                        let revised = (item["revised_prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                                        slotsByOutputIndex[idx] = .image(
                                            dataBase64: b64,
                                            mimeType: mime,
                                            caption: (revised?.isEmpty == false) ? revised : nil
                                        )
                                        deltaTracker.markVisibleDelta()
                                    }
                                default:
                                    break
                                }
                            }
                        }
                    }
                    finalizeTurn()

                case "response.incomplete":
                    if let responseObj = json["response"] as? [String: Any] {
                        if let rawUsage = responseObj["usage"] as? [String: Any] {
                            applyResponsesUsage(rawUsage)
                        }
                        if let incompleteDetails = responseObj["incomplete_details"] as? [String: Any],
                           let reason = incompleteDetails["reason"] as? String, !reason.isEmpty {
                            stopReason = reason
                        } else {
                            stopReason = "incomplete"
                        }
                    } else {
                        stopReason = "incomplete"
                    }
                    finalizeTurn()

                case "response.failed":
                    let responseObj = json["response"] as? [String: Any]
                    let errorDict = (responseObj?["error"] as? [String: Any]) ?? (json["error"] as? [String: Any])
                    let code = (errorDict?["code"] as? String)?.lowercased() ?? ""
                    let message = (errorDict?["message"] as? String) ?? data
                    let mappedStatusCode: Int
                    if code.contains("rate_limit") {
                        mappedStatusCode = 429
                    } else if code.contains("overload") {
                        mappedStatusCode = 529
                    } else if code.contains("server_error") || code.contains("unavailable") {
                        mappedStatusCode = 503
                    } else if code.contains("context_length") {
                        mappedStatusCode = 400
                    } else {
                        mappedStatusCode = 500
                    }
                    throw classifyProviderError(
                        statusCode: mappedStatusCode,
                        body: message,
                        provider: config.activeProvider
                    )

                case "error":
                    let errorDict = (json["error"] as? [String: Any]) ?? json
                    let message = (errorDict["message"] as? String) ?? data
                    let mappedCode = inferOpenAISSEErrorCode(errorDict: errorDict)
                    throw classifyProviderError(
                        statusCode: mappedCode,
                        body: message,
                        provider: config.activeProvider
                    )

                default:
                    break
                }
            }

            finalizeTurn()
        }
    }

    private static func buildOpenAIResponsesInput(_ messages: [LCAgentMessage]) -> [[String: Any]] {
        var input: [[String: Any]] = []

        for message in messages {
            switch message.role {
            case .assistant:
                var pendingAssistantText: [[String: Any]] = []
                func flushAssistantText() {
                    guard !pendingAssistantText.isEmpty else { return }
                    input.append([
                        "type": "message",
                        "role": "assistant",
                        "content": pendingAssistantText
                    ])
                    pendingAssistantText.removeAll(keepingCapacity: true)
                }

                for block in message.blocks {
                    switch block {
                    case .providerReasoning(let provider, _, _, let opaqueData):
                        if provider == "openai_responses",
                           let opaqueData,
                           let rawItem = parseJSONObject(opaqueData) {
                            flushAssistantText()
                            input.append(rawItem)
                        }
                    case .text(let text):
                        if !text.isEmpty {
                            pendingAssistantText.append([
                                "type": "output_text",
                                "text": text
                            ])
                        }
                    case .toolUse(let call):
                        flushAssistantText()
                        input.append([
                            "type": "function_call",
                            "call_id": call.id,
                            "name": call.name,
                            "arguments": call.inputJSON.isEmpty ? "{}" : call.inputJSON
                        ])
                    case .thinking, .toolResult, .image:
                        break
                    }
                }
                flushAssistantText()

            case .tool, .user:
                var trailingUserParts: [[String: Any]] = []
                var trailingToolImages: [(name: String, mimeType: String, base64: String)] = []

                for block in message.blocks {
                    switch block {
                    case .toolResult(let payload):
                        let outputText = payload.isError ? "Error: \(payload.content)" : payload.content
                        input.append([
                            "type": "function_call_output",
                            "call_id": payload.toolUseId,
                            "output": outputText
                        ])
                        if let imageBase64 = payload.imageBase64, !imageBase64.isEmpty {
                            trailingToolImages.append((name: payload.name, mimeType: sniffBase64ImageMIMEType(imageBase64), base64: imageBase64))
                        }
                    case .text(let text):
                        if !text.isEmpty {
                            trailingUserParts.append([
                                "type": "input_text",
                                "text": text
                            ])
                        }
                    case .image(let dataBase64, let mimeType, let caption):
                        if let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
                            trailingUserParts.append([
                                "type": "input_text",
                                "text": caption
                            ])
                        }
                        if !dataBase64.isEmpty {
                            let resolvedMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? "image/jpeg"
                                : mimeType
                            trailingUserParts.append([
                                "type": "input_image",
                                "image_url": "data:\(resolvedMime);base64,\(dataBase64)"
                            ])
                        }
                    case .thinking, .toolUse, .providerReasoning:
                        break
                    }
                }

                if !trailingToolImages.isEmpty {
                    if trailingUserParts.isEmpty {
                        trailingUserParts.append([
                            "type": "input_text",
                            "text": "Image output captured from tool \(trailingToolImages.map(\.name).joined(separator: ", ")):"
                        ])
                    }
                    for img in trailingToolImages {
                        trailingUserParts.append([
                            "type": "input_image",
                            "image_url": "data:\(img.mimeType);base64,\(img.base64)"
                        ])
                    }
                }

                if !trailingUserParts.isEmpty {
                    input.append([
                        "type": "message",
                        "role": "user",
                        "content": trailingUserParts
                    ])
                }
            }
        }

        return input
    }

    // MARK: - 3. Native Google Gemini & Vertex AI

    private static func isGemini3SeriesModel(_ modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("gemini-3") || lower.contains("gemini-4")
    }

    private static func geminiThinkingConfig(
        for modelID: String,
        config: LCAgentProviderConfig
    ) -> [String: Any]? {
        let lower = modelID.lowercased()
        let thinkingDisabled = !config.enableThinking || config.reasoningEffort.isDisabled

        // Gemini 3.x / 4.x use ONLY thinkingLevel (NEVER thinkingBudget — mutually exclusive!).
        // Omitting thinkingLevel in .auto activates Gemini 3 native dynamic thinking.
        if isGemini3SeriesModel(modelID) {
            if thinkingDisabled {
                return [
                    "thinkingLevel": "MINIMAL"
                ]
            }
            var payload: [String: Any] = ["includeThoughts": true]
            if let level = config.reasoningEffort.gemini3Level() {
                payload["thinkingLevel"] = level
            }
            return payload
        }

        // Gemini 2.5 uses ONLY thinkingBudget (NEVER thinkingLevel — mutually exclusive!).
        // Skip thinkingConfig on dedicated Gemini 2.5 image-generation models (e.g. gemini-2.5-flash-image).
        if lower.contains("gemini-2.5") {
            if isImageGenerationModelID(modelID) {
                return nil
            }
            let isFlash = lower.contains("flash")
            if thinkingDisabled {
                return [
                    "thinkingBudget": isFlash ? 0 : 1024
                ]
            }
            return [
                "includeThoughts": true,
                "thinkingBudget": config.reasoningEffort.gemini25Budget(isFlash: isFlash)
            ]
        }

        if !thinkingDisabled && lower.contains("thinking") {
            return ["includeThoughts": true]
        }
        return nil
    }

    private static func streamGeminiNative(
        config: LCAgentProviderConfig,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride?,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil,
        fastFailOnRateLimit: Bool = false
    ) async throws {
        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let credential = try await resolveCredential(config: config, credentialOverride: credentialOverride)
        let modelID = config.selectedModelID
        let endpoint = try resolveGeminiStreamURL(baseURL: baseURL, modelID: modelID)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyRequestHeaders(to: &request, config: config, credential: credential, isStreaming: true)

        var body: [String: Any] = [
            "contents": buildGeminiContents(messages, modelID: modelID)
        ]

        if !systemPrompt.isEmpty {
            let parts = splitSystemPrompt(systemPrompt)
            var sysParts: [[String: Any]] = [["text": parts.stablePrefix]]
            if let dynamicSuffix = parts.dynamicSuffix {
                sysParts.append(["text": dynamicSuffix])
            }
            body["systemInstruction"] = [
                "parts": sysParts
            ]
        }

        if !tools.isEmpty {
            let declarations: [[String: Any]] = tools.map { tool in
                var declaration: [String: Any] = [
                    "name": tool.name,
                    "description": tool.description
                ]
                let sanitized = sanitizeSchemaForGemini(.object(tool.inputSchema))
                if let params = sanitized as? [String: Any],
                   let props = params["properties"] as? [String: Any],
                   !props.isEmpty {
                    declaration["parameters"] = params
                }
                return declaration
            }
            body["tools"] = [
                ["functionDeclarations": declarations]
            ]
        }

        var generationConfig: [String: Any] = [:]
        if let thinkingConfig = geminiThinkingConfig(for: modelID, config: config) {
            generationConfig["thinkingConfig"] = thinkingConfig
        }
        let lowerModel = modelID.lowercased()
        if lowerModel.contains("-image") || lowerModel.contains("image-preview") || lowerModel.contains("nano-banana") {
            generationConfig["responseModalities"] = ["TEXT", "IMAGE"]
        }
        if !generationConfig.isEmpty {
            body["generationConfig"] = generationConfig
        }

        request.httpBody = try serializeJSON(body)
        let preparedRequest = request

        try await executeWithStreamRetry(
            continuation: continuation,
            outerTracker: outerTracker,
            fastFailOnRateLimit: fastFailOnRateLimit
        ) { deltaTracker in
            let (bytes, _) = try await RetryingBackend.openStreamOnce(
                for: preparedRequest,
                provider: config.activeProvider
            )

            var textBuffer = ""
            var thinkingBuffer = ""
            var thoughtSignatureBuffer: String? = nil
            var generatedImages: [(dataBase64: String, mimeType: String)] = []
            var seenImageFingerprints: Set<String> = []
            var toolCalls: [LCAgentToolCall] = []
            var usage = LCAgentTokenUsage()
            var stopReason = "STOP"

            try await streamSSEEvents(from: bytes) { _, data in
                guard !data.isEmpty, data != "[DONE]" else { return }
                guard let json = parseJSONObject(data) else { return }

                if let errorDict = json["error"] as? [String: Any] {
                    let rawCode = intValue(errorDict["code"])
                    let statusStr = (errorDict["status"] as? String)?.uppercased() ?? ""
                    let mappedCode: Int
                    if let rawCode, (400...599).contains(rawCode) {
                        mappedCode = rawCode
                    } else if statusStr == "RESOURCE_EXHAUSTED" {
                        mappedCode = 429
                    } else if statusStr == "UNAVAILABLE" {
                        mappedCode = 503
                    } else {
                        mappedCode = 500
                    }
                    let message = (errorDict["message"] as? String) ?? data
                    throw classifyProviderError(
                        statusCode: mappedCode,
                        body: message,
                        provider: config.activeProvider
                    )
                }

                if let usageMeta = json["usageMetadata"] as? [String: Any] {
                    if let promptCount = intValue(usageMeta["promptTokenCount"]) {
                        usage.inputTokens = promptCount
                    }
                    let candidatesCount = intValue(usageMeta["candidatesTokenCount"]) ?? 0
                    let thoughtsCount = intValue(usageMeta["thoughtsTokenCount"]) ?? 0
                    if thoughtsCount > 0 {
                        usage.reasoningTokens = thoughtsCount
                    }
                    if candidatesCount + thoughtsCount > 0 {
                        usage.outputTokens = candidatesCount + thoughtsCount
                    }
                    if let cachedCount = intValue(usageMeta["cachedContentTokenCount"]) {
                        usage.cachedTokens = cachedCount
                        usage.cacheReadTokens = cachedCount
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
                    let partThoughtSig = (part["thoughtSignature"] as? String).flatMap { $0.isEmpty ? nil : $0 }

                    if let isThought = part["thought"] as? Bool, isThought {
                        if let thoughtText = part["text"] as? String, !thoughtText.isEmpty {
                            thinkingBuffer.append(thoughtText)
                            deltaTracker.markVisibleDelta()
                            continuation.yield(.thinkingDelta(thoughtText))
                        }
                        if let sig = partThoughtSig {
                            thoughtSignatureBuffer = sig
                        }
                    } else if let text = part["text"] as? String, !text.isEmpty {
                        textBuffer.append(text)
                        if let sig = partThoughtSig, thoughtSignatureBuffer == nil {
                            thoughtSignatureBuffer = sig
                        }
                        deltaTracker.markVisibleDelta()
                        continuation.yield(.textDelta(text))
                    }

                    if let inline = (part["inlineData"] as? [String: Any]) ?? (part["inline_data"] as? [String: Any]),
                       let rawData = (inline["data"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !rawData.isEmpty {
                        let explicitMime = (inline["mimeType"] as? String) ?? (inline["mime_type"] as? String)
                        let mime = (explicitMime?.isEmpty == false) ? explicitMime! : sniffBase64ImageMIMEType(rawData)
                        let fingerprint = "\(rawData.count):\(rawData.prefix(64)):\(rawData.suffix(32))"
                        if seenImageFingerprints.insert(fingerprint).inserted {
                            generatedImages.append((dataBase64: rawData, mimeType: mime))
                            deltaTracker.markVisibleDelta()
                        }
                    }

                    if let functionCall = part["functionCall"] as? [String: Any],
                       let name = functionCall["name"] as? String, !name.isEmpty {
                        let rawID = (functionCall["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let callID = (rawID?.isEmpty == false)
                            ? rawID!
                            : "call_\(UUID().uuidString.prefix(12))"
                        let argsObj = functionCall["args"] ?? [:]
                        let argsJSON = serializeCompactJSONString(argsObj) ?? "{}"
                        let toolCall = LCAgentToolCall(
                            id: callID,
                            name: name,
                            inputJSON: argsJSON,
                            thoughtSignature: partThoughtSig
                        )
                        toolCalls.append(toolCall)
                        deltaTracker.markVisibleDelta()
                        continuation.yield(.toolInputDelta(id: callID, name: name, partialJSON: argsJSON))
                    }
                }
            }

            var blocks: [LCAgentContentBlock] = []
            if !thinkingBuffer.isEmpty || thoughtSignatureBuffer != nil {
                blocks.append(
                    .providerReasoning(
                        provider: "gemini_thought",
                        text: thinkingBuffer.isEmpty ? nil : thinkingBuffer,
                        signature: thoughtSignatureBuffer,
                        opaqueData: nil
                    )
                )
            }
            if !textBuffer.isEmpty {
                blocks.append(.text(textBuffer))
            }
            for image in generatedImages {
                blocks.append(
                    .image(
                        dataBase64: image.dataBase64,
                        mimeType: image.mimeType,
                        caption: nil
                    )
                )
            }
            for call in toolCalls {
                blocks.append(.toolUse(call))
            }

            continuation.yield(.completedTurn(blocks: blocks, usage: usage, stopReason: stopReason))
        }
    }

    private static func buildGeminiContents(
        _ messages: [LCAgentMessage],
        modelID: String
    ) -> [[String: Any]] {
        var result: [[String: Any]] = []
        let isGemini3OrNewer = isGemini3SeriesModel(modelID)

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
            var didEmitFunctionCallInTurn = false

            for block in message.blocks {
                switch block {
                case .text(let text):
                    if !text.isEmpty {
                        parts.append(["text": text])
                    }
                case .thinking, .providerReasoning:
                    break
                case .toolUse(let call):
                    let args = parseJSONObject(call.inputJSON) ?? [:]
                    var functionCallDict: [String: Any] = [
                        "name": call.name,
                        "args": args
                    ]
                    if !call.id.isEmpty {
                        functionCallDict["id"] = call.id
                    }
                    var part: [String: Any] = [
                        "functionCall": functionCallDict
                    ]
                    if let thoughtSig = call.thoughtSignature, !thoughtSig.isEmpty {
                        part["thoughtSignature"] = thoughtSig
                    } else if isGemini3OrNewer && !didEmitFunctionCallInTurn {
                        // Gemini 3 requires a thoughtSignature on the first functionCall of each model turn;
                        // inject the official validator-skip sentinel for migrated/cross-provider history.
                        part["thoughtSignature"] = "skip_thought_signature_validator"
                    }
                    didEmitFunctionCallInTurn = true
                    parts.append(part)
                case .toolResult(let payload):
                    var functionResponse: [String: Any] = [
                        "name": payload.name,
                        "response": [
                            "result": payload.content,
                            "isError": payload.isError
                        ]
                    ]
                    if !payload.toolUseId.isEmpty {
                        functionResponse["id"] = payload.toolUseId
                    }
                    parts.append([
                        "functionResponse": functionResponse
                    ])
                    if let imageBase64 = payload.imageBase64, !imageBase64.isEmpty {
                        parts.append([
                            "inlineData": [
                                "mimeType": sniffBase64ImageMIMEType(imageBase64),
                                "data": imageBase64
                            ]
                        ])
                    }
                case .image(let dataBase64, let mimeType, let caption):
                    if !dataBase64.isEmpty {
                        let resolvedMime = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? "image/jpeg"
                            : mimeType
                        parts.append([
                            "inlineData": [
                                "mimeType": resolvedMime,
                                "data": dataBase64
                            ]
                        ])
                    }
                    if let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines), !caption.isEmpty {
                        parts.append(["text": caption])
                    }
                }
            }

            appendParts(role: geminiRole, parts: parts)
        }

        return result
    }

    private static func sanitizeSchemaForGemini(_ value: LCJSONValue, isRoot: Bool = true) -> Any {
        let disallowedKeys: Set<String> = ["$schema", "$id", "additionalProperties", "default", "examples"]
        switch value {
        case .object(let dict):
            var sanitized: [String: Any] = [:]
            for (key, nested) in dict where !disallowedKeys.contains(key) {
                if key == "properties", case .object(let propertiesDict) = nested {
                    var sanitizedProps: [String: Any] = [:]
                    for (propName, propSchema) in propertiesDict {
                        sanitizedProps[propName] = sanitizeSchemaForGemini(propSchema, isRoot: false)
                    }
                    sanitized["properties"] = sanitizedProps
                } else {
                    sanitized[key] = sanitizeSchemaForGemini(nested, isRoot: false)
                }
            }

            let schemaType = (sanitized["type"] as? String)?.lowercased()
            if schemaType == "object" {
                if (sanitized["properties"] as? [String: Any])?.isEmpty != false {
                    sanitized.removeValue(forKey: "properties")
                    sanitized.removeValue(forKey: "required")
                    if !isRoot {
                        sanitized["type"] = "string"
                        let suffix = " (JSON object string)"
                        if let desc = sanitized["description"] as? String, !desc.isEmpty {
                            if !desc.hasSuffix(suffix) {
                                sanitized["description"] = desc + suffix
                            }
                        } else {
                            sanitized["description"] = "JSON object string"
                        }
                    }
                }
            } else if schemaType == "array" {
                if (sanitized["items"] as? [String: Any])?.isEmpty != false {
                    sanitized["items"] = ["type": "string"]
                }
            }

            return sanitized
        case .array(let array):
            return array.map { sanitizeSchemaForGemini($0, isRoot: false) }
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
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        outerTracker: StreamDeltaTracker? = nil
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

            let instructionsText = buildAppleInstructions(systemPrompt: splitSystemPrompt(systemPrompt).joinedPlain, tools: tools)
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
                            outerTracker?.markVisibleDelta()
                            continuation.yield(.textDelta(delta))
                        }
                    } else if current != accumulated {
                        let shared = current.commonPrefix(with: accumulated)
                        let delta = String(current.dropFirst(shared.count))
                        if !delta.isEmpty {
                            outerTracker?.markVisibleDelta()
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
                case .image(_, let mimeType, let caption):
                    let trimmedCaption = caption?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let label = (trimmedCaption?.isEmpty == false) ? trimmedCaption! : mimeType
                    segments.append("[Attached image: \(label)]")
                case .text, .thinking, .providerReasoning:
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

    private static func fetchModelsStrict(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride? = nil
    ) async throws -> [LCAgentModelOption] {
        let provider = config.activeProvider
        let wireFormat = config.activeWireFormat
        if wireFormat == .appleOnDevice || provider == .appleFoundationModels {
            return LCAgentProviderKind.appleFoundationModels.fallbackModels
        }
        if wireFormat == .awsBedrockConverse || provider == .awsBedrock {
            return try await LCAgentBedrockClient.fetchModels(
                config: config,
                session: apiSession,
                credentialOverride: credentialOverride,
                extraHeaders: config.sanitizedExtraHeaders()
            )
        }

        let baseURL = try LCAgentEndpointValidator.validate(config.resolvedBaseURL)
        let credential = try await resolveCredential(config: config, credentialOverride: credentialOverride)

        switch wireFormat {
        case .claudeMessages:
            var allModels: [LCAgentModelOption] = []
            var afterID: String? = nil
            var seenCursors: Set<String> = []

            for _ in 0..<5 {
                try Task.checkCancellation()
                let endpoint = resolveAnthropicModelsURL(baseURL: baseURL, limit: 1000, afterID: afterID)
                var request = URLRequest(url: endpoint)
                request.httpMethod = "GET"
                request.timeoutInterval = 30
                applyRequestHeaders(to: &request, config: config, credential: credential, isStreaming: false)

                let (data, _) = try await RetryingBackend.data(for: request, provider: provider)
                let pageModels = parseModelListResponse(data: data, provider: provider, wireFormat: wireFormat)
                allModels.append(contentsOf: pageModels)

                guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      (root["has_more"] as? Bool) == true,
                      let nextCursor = root["last_id"] as? String,
                      !nextCursor.isEmpty,
                      seenCursors.insert(nextCursor).inserted else {
                    break
                }
                afterID = nextCursor
            }
            return deduplicateModels(allModels)

        case .geminiNative:
            var allModels: [LCAgentModelOption] = []
            var nextPageToken: String? = nil
            var seenTokens: Set<String> = []

            for _ in 0..<5 {
                try Task.checkCancellation()
                let endpoint = resolveGeminiModelsURL(baseURL: baseURL, pageSize: 1000, pageToken: nextPageToken)
                var request = URLRequest(url: endpoint)
                request.httpMethod = "GET"
                request.timeoutInterval = 30
                applyRequestHeaders(to: &request, config: config, credential: credential, isStreaming: false)

                let (data, _) = try await RetryingBackend.data(for: request, provider: provider)
                let pageModels = parseModelListResponse(data: data, provider: provider, wireFormat: wireFormat)
                allModels.append(contentsOf: pageModels)

                guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let token = root["nextPageToken"] as? String,
                      !token.isEmpty,
                      seenTokens.insert(token).inserted else {
                    break
                }
                nextPageToken = token
            }
            return deduplicateModels(allModels)

        case .openAIChat, .openAIResponses:
            let endpoint = resolveOpenAIModelsURL(baseURL: baseURL, provider: provider)
            var request = URLRequest(url: endpoint)
            request.httpMethod = "GET"
            request.timeoutInterval = 30
            applyRequestHeaders(to: &request, config: config, credential: credential, isStreaming: false)

            var primaryError: Error? = nil
            var primaryModels: [LCAgentModelOption] = []

            do {
                let (data, _) = try await RetryingBackend.data(for: request, provider: provider)
                primaryModels = parseModelListResponse(data: data, provider: provider, wireFormat: wireFormat)
            } catch let error as LCAgentError {
                if provider == .custom, case .httpError(let code, _) = error, code == 404 {
                    primaryError = error
                } else {
                    throw error
                }
            }

            if provider == .custom {
                // Best-effort LM Studio GET <origin>/api/v0/models to enrich max_context_length & loaded state
                // (or serve as model list when /v1/models returned 404 or empty).
                let lmStudioModels = await fetchLMStudioModelsBestEffort(
                    baseURL: baseURL,
                    config: config,
                    credential: credential
                )
                if !primaryModels.isEmpty {
                    if !lmStudioModels.isEmpty {
                        let enriched = mergeLocalModelMetadata(primary: primaryModels, metadata: lmStudioModels)
                        return deduplicateModels(enriched)
                    }
                    return deduplicateModels(primaryModels)
                }
                if !lmStudioModels.isEmpty {
                    return deduplicateModels(lmStudioModels)
                }

                // Fallback to Ollama GET <origin>/api/tags + best-effort POST /api/show context enrichment.
                let ollamaURL = resolveOllamaTagsURL(baseURL: baseURL)
                var ollamaRequest = URLRequest(url: ollamaURL)
                ollamaRequest.httpMethod = "GET"
                ollamaRequest.timeoutInterval = 20
                applyRequestHeaders(to: &ollamaRequest, config: config, credential: credential, isStreaming: false)

                if let (ollamaData, _) = try? await RetryingBackend.data(for: ollamaRequest, provider: provider) {
                    var ollamaModels = parseOllamaTagsResponse(data: ollamaData, provider: provider)
                    if !ollamaModels.isEmpty {
                        let activeID = config.selectedModelID
                        if let activeIdx = ollamaModels.firstIndex(where: { $0.id == activeID }) {
                            if let showContext = await fetchOllamaModelContextWindowBestEffort(
                                baseURL: baseURL,
                                modelName: ollamaModels[activeIdx].id,
                                config: config,
                                credential: credential
                            ) {
                                let existing = ollamaModels[activeIdx]
                                ollamaModels[activeIdx] = LCAgentModelOption(
                                    id: existing.id,
                                    displayName: existing.displayName,
                                    provider: existing.provider,
                                    contextWindow: showContext,
                                    supportsThinking: existing.supportsThinking,
                                    supportsVision: existing.supportsVision,
                                    supportsText: existing.supportsText,
                                    supportsAudio: existing.supportsAudio,
                                    supportsVideo: existing.supportsVideo,
                                    supportsDocuments: existing.supportsDocuments,
                                    supportsImageGeneration: existing.supportsImageGeneration,
                                    supportsTools: existing.supportsTools,
                                    maxOutputTokens: existing.maxOutputTokens
                                )
                            }
                        }
                        return deduplicateModels(ollamaModels)
                    }
                }
            }

            if !primaryModels.isEmpty {
                return deduplicateModels(primaryModels)
            }
            if let primaryError {
                throw primaryError
            }
            return []

        case .awsBedrockConverse:
            return try await LCAgentBedrockClient.fetchModels(
                config: config,
                session: apiSession,
                credentialOverride: credentialOverride,
                extraHeaders: config.sanitizedExtraHeaders()
            )

        case .appleOnDevice:
            return LCAgentProviderKind.appleFoundationModels.fallbackModels
        }
    }

    private static func fetchLMStudioModelsBestEffort(
        baseURL: URL,
        config: LCAgentProviderConfig,
        credential: ResolvedCredential
    ) async -> [LCAgentModelOption] {
        let lmURL = resolveLMStudioModelsURL(baseURL: baseURL)
        var request = URLRequest(url: lmURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 2.0
        applyRequestHeaders(to: &request, config: config, credential: credential, isStreaming: false)

        guard let (data, response) = try? await apiSession.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode) else {
            return []
        }
        return parseLMStudioModelsResponse(data: data, provider: config.activeProvider)
    }

    private static func parseLMStudioModelsResponse(
        data: Data,
        provider: LCAgentProviderKind
    ) -> [LCAgentModelOption] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let items = root["data"] as? [[String: Any]] else {
            return []
        }

        return items.compactMap { item -> LCAgentModelOption? in
            guard let id = (item["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !id.isEmpty else {
                return nil
            }
            let modelType = (item["type"] as? String)?.lowercased() ?? ""
            if modelType == "embeddings" || modelType == "embedding" {
                return nil
            }
            let maxContext = intValue(item["max_context_length"])
                ?? intValue(item["loaded_context_length"])
                ?? intValue(item["context_length"])
                ?? defaultContextWindow(for: id, provider: provider)
            let state = (item["state"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let displayName: String
            if state == "loaded" {
                displayName = "\(id) (Loaded)"
            } else {
                displayName = id
            }
            let supportsVision = (modelType == "vlm") || heuristicSupportsVision(for: id)
            return LCAgentModelOption(
                id: id,
                displayName: displayName,
                provider: provider,
                contextWindow: maxContext,
                supportsThinking: heuristicSupportsThinking(for: id),
                supportsVision: supportsVision,
                supportsText: true,
                supportsAudio: heuristicSupportsAudio(for: id),
                supportsVideo: heuristicSupportsVideo(for: id),
                supportsDocuments: heuristicSupportsDocuments(for: id),
                supportsImageGeneration: heuristicSupportsImageGeneration(for: id),
                supportsTools: heuristicSupportsTools(for: id, provider: provider)
            )
        }
    }

    private static func mergeLocalModelMetadata(
        primary: [LCAgentModelOption],
        metadata: [LCAgentModelOption]
    ) -> [LCAgentModelOption] {
        let lookup = Dictionary(uniqueKeysWithValues: metadata.map { ($0.id, $0) })
        return primary.map { model in
            guard let enriched = lookup[model.id] else { return model }
            return LCAgentModelOption(
                id: model.id,
                displayName: enriched.displayName,
                provider: model.provider,
                contextWindow: enriched.contextWindow,
                supportsThinking: model.supportsThinking || enriched.supportsThinking,
                supportsVision: model.supportsVision || enriched.supportsVision,
                supportsText: model.supportsText || enriched.supportsText,
                supportsAudio: model.supportsAudio || enriched.supportsAudio,
                supportsVideo: model.supportsVideo || enriched.supportsVideo,
                supportsDocuments: model.supportsDocuments || enriched.supportsDocuments,
                supportsImageGeneration: model.supportsImageGeneration || enriched.supportsImageGeneration,
                supportsTools: model.supportsTools || enriched.supportsTools,
                maxOutputTokens: enriched.maxOutputTokens ?? model.maxOutputTokens
            )
        }
    }

    private static func fetchOllamaModelContextWindowBestEffort(
        baseURL: URL,
        modelName: String,
        config: LCAgentProviderConfig,
        credential: ResolvedCredential
    ) async -> Int? {
        let showURL = resolveOllamaShowURL(baseURL: baseURL)
        var request = URLRequest(url: showURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 2.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyRequestHeaders(to: &request, config: config, credential: credential, isStreaming: false)
        guard let bodyData = try? serializeJSON(["model": modelName]) else { return nil }
        request.httpBody = bodyData

        guard let (data, response) = try? await apiSession.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        if let modelInfo = root["model_info"] as? [String: Any] {
            for (key, value) in modelInfo where key.lowercased().hasSuffix(".context_length") {
                if let ctx = intValue(value), ctx > 0 {
                    return ctx
                }
            }
        }
        if let params = root["parameters"] as? String {
            for line in params.components(separatedBy: .newlines) {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2 && parts[0].lowercased() == "num_ctx",
                   let ctx = Int(parts[1]), ctx > 0 {
                    return ctx
                }
            }
        }
        return nil
    }

    private static func deduplicateModels(_ models: [LCAgentModelOption]) -> [LCAgentModelOption] {
        var seen: Set<String> = []
        var result: [LCAgentModelOption] = []
        result.reserveCapacity(models.count)
        for model in models {
            if seen.insert(model.id).inserted {
                result.append(model)
            }
        }
        return result
    }

    static func parseModelListResponse(
        data: Data,
        provider: LCAgentProviderKind,
        wireFormat: LCAgentWireFormat
    ) -> [LCAgentModelOption] {
        guard let parsedJSON = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        let fallbackLookup = Dictionary(
            uniqueKeysWithValues: provider.fallbackModels.map { ($0.id, $0) }
        )

        if wireFormat == .geminiNative {
            guard let root = parsedJSON as? [String: Any],
                  let rawModels = root["models"] as? [[String: Any]] else {
                return []
            }
            let mapped: [LCAgentModelOption] = rawModels.compactMap { item -> LCAgentModelOption? in
                guard let fullName = item["name"] as? String else { return nil }
                if let methods = item["supportedGenerationMethods"] as? [String],
                   !methods.contains("generateContent") {
                    return nil
                }
                let cleanID = fullName.hasPrefix("models/") ? String(fullName.dropFirst("models/".count)) : fullName
                guard !cleanID.isEmpty else { return nil }
                let lower = cleanID.lowercased()
                let displayName = (item["displayName"] as? String) ?? fallbackLookup[cleanID]?.displayName ?? cleanID
                let inputLimit = intValue(item["inputTokenLimit"]) ?? fallbackLookup[cleanID]?.contextWindow ?? 1_048_576
                let outputLimit = intValue(item["outputTokenLimit"]) ?? fallbackLookup[cleanID]?.maxOutputTokens
                let supportsImageGen = lower.contains("-image")
                    || lower.contains("image-preview")
                    || lower.contains("nano-banana")
                let isModernGeminiMultimodal = lower.contains("gemini-1.5")
                    || lower.contains("gemini-2.0")
                    || lower.contains("gemini-2.5")
                    || lower.contains("gemini-3")
                    || lower.contains("gemini-4")
                let jsonThinking = (item["thinking"] as? Bool) == true
                let supportsThinking: Bool
                if supportsImageGen && !lower.contains("gemini-3") {
                    supportsThinking = jsonThinking
                } else {
                    supportsThinking = jsonThinking
                        || lower.contains("2.5")
                        || lower.contains("thinking")
                        || lower.contains("gemini-3")
                        || lower.contains("gemini-4")
                        || (lower.contains("pro") && !lower.contains("1.0"))
                }
                let supportsVision = isModernGeminiMultimodal
                    || supportsImageGen
                    || lower.contains("vision")
                    || (fallbackLookup[cleanID]?.supportsVision ?? false)
                let supportsAudio = isModernGeminiMultimodal && !supportsImageGen
                let supportsVideo = isModernGeminiMultimodal && !supportsImageGen
                let supportsDocuments = isModernGeminiMultimodal && !supportsImageGen
                let supportsTools = !supportsImageGen && !lower.contains("gemma")
                return LCAgentModelOption(
                    id: cleanID,
                    displayName: displayName,
                    provider: provider,
                    contextWindow: inputLimit,
                    supportsThinking: supportsThinking,
                    supportsVision: supportsVision,
                    supportsText: true,
                    supportsAudio: supportsAudio,
                    supportsVideo: supportsVideo,
                    supportsDocuments: supportsDocuments,
                    supportsImageGeneration: supportsImageGen,
                    supportsTools: supportsTools,
                    maxOutputTokens: outputLimit
                )
            }
            return deduplicateModels(mapped)
        }

        // Support {data: [...]}, {models: [...]}, top-level [...], and string arrays ["model-id", ...].
        var rawItems: [Any] = []
        if let root = parsedJSON as? [String: Any] {
            if let dataArray = root["data"] as? [Any] {
                rawItems = dataArray
            } else if let modelsArray = root["models"] as? [Any] {
                rawItems = modelsArray
            }
        } else if let array = parsedJSON as? [Any] {
            rawItems = array
        }

        guard !rawItems.isEmpty else { return [] }

        struct ParsedEntry {
            let option: LCAgentModelOption
            let created: Int
        }

        var entries: [ParsedEntry] = rawItems.compactMap { element -> ParsedEntry? in
            if let idString = element as? String {
                let id = idString.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { return nil }
                if let known = fallbackLookup[id] {
                    return ParsedEntry(option: known, created: 0)
                }
                return ParsedEntry(
                    option: makeHeuristicModelOption(id: id, displayName: id, provider: provider, contextWindow: nil),
                    created: 0
                )
            }

            guard let item = element as? [String: Any] else { return nil }
            let rawID = (item["id"] as? String)
                ?? (item["model"] as? String)
                ?? (item["name"] as? String)
            guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                return nil
            }

            let created = intValue(item["created"]) ?? intValue(item["created_at"]) ?? 0

            if provider == .openRouter {
                let displayName = (item["name"] as? String)
                    ?? (item["display_name"] as? String)
                    ?? fallbackLookup[id]?.displayName
                    ?? id
                let topProvider = item["top_provider"] as? [String: Any]
                let contextWindow = intValue(topProvider?["context_length"])
                    ?? intValue(item["context_length"])
                    ?? fallbackLookup[id]?.contextWindow
                    ?? defaultContextWindow(for: id, provider: provider)
                let maxOutputTokens = intValue(topProvider?["max_completion_tokens"])
                    ?? intValue(item["max_completion_tokens"])
                    ?? fallbackLookup[id]?.maxOutputTokens
                let architecture = item["architecture"] as? [String: Any]
                let inputModalities = (architecture?["input_modalities"] as? [String])?.map { $0.lowercased() } ?? []
                let outputModalities = (architecture?["output_modalities"] as? [String])?.map { $0.lowercased() } ?? []
                let modalityString = (architecture?["modality"] as? String)?.lowercased() ?? ""
                let modalityParts = modalityString.components(separatedBy: "->")
                let inputModalityStr = modalityParts.first ?? modalityString
                let outputModalityStr = modalityParts.count > 1 ? modalityParts[1] : ""

                let hasExplicitInputModalities = !inputModalities.isEmpty
                let supportsText = hasExplicitInputModalities
                    ? inputModalities.contains("text")
                    : true
                let supportsVision = hasExplicitInputModalities
                    ? inputModalities.contains("image")
                    : (inputModalityStr.contains("image") || heuristicSupportsVision(for: id))
                let supportsAudio = hasExplicitInputModalities
                    ? inputModalities.contains("audio")
                    : (inputModalityStr.contains("audio") || heuristicSupportsAudio(for: id))
                let supportsVideo = hasExplicitInputModalities
                    ? inputModalities.contains("video")
                    : (inputModalityStr.contains("video") || heuristicSupportsVideo(for: id))
                let supportsDocuments = hasExplicitInputModalities
                    ? (inputModalities.contains("file") || inputModalities.contains("document"))
                    : heuristicSupportsDocuments(for: id)
                let supportsImageGen = !outputModalities.isEmpty
                    ? outputModalities.contains("image")
                    : (outputModalityStr.contains("image") || heuristicSupportsImageGeneration(for: id))

                let supportedParams = (item["supported_parameters"] as? [String])?.map { $0.lowercased() } ?? []
                let supportsThinking = supportedParams.contains("reasoning")
                    || supportedParams.contains("include_reasoning")
                    || heuristicSupportsThinking(for: id)
                let supportsTools = !supportedParams.isEmpty
                    ? (supportedParams.contains("tools") || supportedParams.contains("tool_choice"))
                    : heuristicSupportsTools(for: id, provider: provider)

                return ParsedEntry(
                    option: LCAgentModelOption(
                        id: id,
                        displayName: displayName,
                        provider: provider,
                        contextWindow: contextWindow,
                        supportsThinking: supportsThinking,
                        supportsVision: supportsVision,
                        supportsText: supportsText,
                        supportsAudio: supportsAudio,
                        supportsVideo: supportsVideo,
                        supportsDocuments: supportsDocuments,
                        supportsImageGeneration: supportsImageGen,
                        supportsTools: supportsTools,
                        maxOutputTokens: maxOutputTokens
                    ),
                    created: created
                )
            }

            let topProvider = item["top_provider"] as? [String: Any]
            let parsedContext = intValue(item["context_length"])
                ?? intValue(item["context_window"])
                ?? intValue(item["max_model_len"])
                ?? intValue(item["max_context_length"])
                ?? intValue(item["inputTokenLimit"])
                ?? intValue(topProvider?["context_length"])
            let parsedMaxOutput = intValue(item["max_output_tokens"])
                ?? intValue(item["max_completion_tokens"])
                ?? intValue(item["outputTokenLimit"])
                ?? intValue(topProvider?["max_completion_tokens"])

            let capabilities = item["capabilities"] as? [String: Any]
            let explicitVision = capabilities?["vision"] as? Bool
            let explicitAudio = capabilities?["audio"] as? Bool
            let explicitFunctionCalling = capabilities?["function_calling"] as? Bool

            if let known = fallbackLookup[id],
               parsedContext == nil,
               explicitVision == nil,
               explicitFunctionCalling == nil {
                return ParsedEntry(option: known, created: created)
            }

            let displayName = (item["display_name"] as? String)
                ?? (item["displayName"] as? String)
                ?? (item["name"] as? String)
                ?? fallbackLookup[id]?.displayName
                ?? id

            let baseOption = makeHeuristicModelOption(
                id: id,
                displayName: displayName,
                provider: provider,
                contextWindow: parsedContext ?? fallbackLookup[id]?.contextWindow,
                maxOutputTokens: parsedMaxOutput ?? fallbackLookup[id]?.maxOutputTokens
            )
            let option: LCAgentModelOption
            if explicitVision != nil || explicitAudio != nil || explicitFunctionCalling != nil {
                option = LCAgentModelOption(
                    id: baseOption.id,
                    displayName: baseOption.displayName,
                    provider: baseOption.provider,
                    contextWindow: baseOption.contextWindow,
                    supportsThinking: baseOption.supportsThinking,
                    supportsVision: explicitVision ?? baseOption.supportsVision,
                    supportsText: baseOption.supportsText,
                    supportsAudio: explicitAudio ?? baseOption.supportsAudio,
                    supportsVideo: baseOption.supportsVideo,
                    supportsDocuments: baseOption.supportsDocuments,
                    supportsImageGeneration: baseOption.supportsImageGeneration,
                    supportsTools: explicitFunctionCalling ?? baseOption.supportsTools,
                    maxOutputTokens: baseOption.maxOutputTokens
                )
            } else {
                option = baseOption
            }
            return ParsedEntry(option: option, created: created)
        }

        if provider == .openAI || provider == .azureOpenAI {
            let excludedSubstrings = [
                "embedding",
                "whisper",
                "tts",
                "dall-e",
                "moderation",
                "omni-moderation",
                "babbage",
                "davinci",
                "realtime",
                "transcribe",
                "sora",
                "audio-preview",
                "gpt-image"
            ]
            let filtered = entries.filter { entry in
                let lower = entry.option.id.lowercased()
                return !excludedSubstrings.contains(where: { lower.contains($0) })
            }
            if !filtered.isEmpty {
                entries = filtered
            }
            entries.sort { lhs, rhs in
                if lhs.created != rhs.created {
                    return lhs.created > rhs.created
                }
                return lhs.option.id < rhs.option.id
            }
        } else if provider == .groq {
            let excludedSubstrings = ["whisper", "playai-tts", "guard", "prompt-guard"]
            let filtered = entries.filter { entry in
                let lower = entry.option.id.lowercased()
                return !excludedSubstrings.contains(where: { lower.contains($0) })
            }
            if !filtered.isEmpty {
                entries = filtered
            }
        } else if provider == .mistral {
            let excludedSubstrings = ["embed", "moderation", "ocr"]
            let filtered = entries.filter { entry in
                let lower = entry.option.id.lowercased()
                return !excludedSubstrings.contains(where: { lower.contains($0) })
            }
            if !filtered.isEmpty {
                entries = filtered
            }
        } else if provider == .xAI {
            let excludedSubstrings = ["grok-2-image", "imagine"]
            let filtered = entries.filter { entry in
                let lower = entry.option.id.lowercased()
                return !excludedSubstrings.contains(where: { lower.contains($0) })
            }
            if !filtered.isEmpty {
                entries = filtered
            }
        }

        return deduplicateModels(entries.map(\.option))
    }

    private static func parseOllamaTagsResponse(
        data: Data,
        provider: LCAgentProviderKind
    ) -> [LCAgentModelOption] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else {
            return []
        }

        return models.compactMap { item -> LCAgentModelOption? in
            let rawID = (item["name"] as? String) ?? (item["model"] as? String)
            guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                return nil
            }
            let details = item["details"] as? [String: Any]
            let paramSize = (details?["parameter_size"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName: String
            if let paramSize, !paramSize.isEmpty, !id.lowercased().contains(paramSize.lowercased()) {
                displayName = "\(id) (\(paramSize))"
            } else {
                displayName = id
            }
            let contextWindow = intValue(item["context_length"])
                ?? intValue(details?["context_length"])
                ?? defaultContextWindow(for: id, provider: provider)
            return makeHeuristicModelOption(
                id: id,
                displayName: displayName,
                provider: provider,
                contextWindow: contextWindow
            )
        }
    }

    private static func makeHeuristicModelOption(
        id: String,
        displayName: String,
        provider: LCAgentProviderKind,
        contextWindow: Int?,
        maxOutputTokens: Int? = nil
    ) -> LCAgentModelOption {
        LCAgentModelOption(
            id: id,
            displayName: displayName,
            provider: provider,
            contextWindow: contextWindow ?? defaultContextWindow(for: id, provider: provider),
            supportsThinking: heuristicSupportsThinking(for: id),
            supportsVision: heuristicSupportsVision(for: id),
            supportsText: true,
            supportsAudio: heuristicSupportsAudio(for: id),
            supportsVideo: heuristicSupportsVideo(for: id),
            supportsDocuments: heuristicSupportsDocuments(for: id),
            supportsImageGeneration: heuristicSupportsImageGeneration(for: id),
            supportsTools: heuristicSupportsTools(for: id, provider: provider),
            maxOutputTokens: maxOutputTokens
        )
    }

    private static func heuristicSupportsThinking(for id: String) -> Bool {
        let lower = id.lowercased()
        if isImageGenerationModelID(id) && !lower.contains("gemini-3") {
            return false
        }
        if isOpenAIReasoningModel(id) {
            return true
        }
        return lower.contains("reasoner")
            || lower.contains("r1")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-3-7")
            || lower.contains("claude-5")
            || lower.contains("gemini-2.5")
            || lower.contains("gemini-3")
            || lower.contains("gemini-4")
            || lower.contains("thinking")
            || lower.contains("qwq")
            || lower.contains("magistral")
    }

    private static func heuristicSupportsVision(for id: String) -> Bool {
        let lower = id.lowercased()
        let bare = bareModelName(id)

        // Explicitly text-only models that would otherwise match broader family prefixes.
        if bare == "o3-mini" || bare.hasPrefix("o3-mini-")
            || bare == "o1-mini" || bare.hasPrefix("o1-mini-")
            || bare == "o1-preview" || bare.hasPrefix("o1-preview-")
            || bare.contains("deepseek-chat")
            || bare.contains("deepseek-reasoner")
            || bare.contains("deepseek-r1")
            || bare.contains("deepseek-v3")
            || bare.contains("qwen2.5-coder")
            || bare.contains("qwen-2.5-coder")
            || bare.contains("codestral")
            || bare.contains("gpt-oss") {
            return false
        }

        return lower.contains("claude-3")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("claude-5")
            || lower.contains("gpt-4")
            || lower.contains("gpt-5")
            || bare == "o1" || bare.hasPrefix("o1-")
            || bare == "o3" || bare.hasPrefix("o3-")
            || bare == "o4" || bare.hasPrefix("o4-")
            || lower.contains("gemini")
            || lower.contains("grok-4")
            || lower.contains("grok-2-vision")
            || lower.contains("pixtral")
            || lower.contains("nova-pro")
            || lower.contains("nova-lite")
            || lower.contains("nova-premier")
            || lower.contains("nova-2")
            || lower.contains("llama-3.2-11b")
            || lower.contains("llama-3.2-90b")
            || lower.contains("llama-4")
            || lower.contains("llama4")
            || lower.contains("vision")
            || lower.contains("llava")
            || lower.contains("-vl")
            || lower.contains("vl-")
            || lower.contains("vl:")
            || lower.contains("omni")
    }

    private static func heuristicSupportsAudio(for id: String) -> Bool {
        let lower = id.lowercased()
        if isImageGenerationModelID(id) {
            return false
        }
        if lower.contains("gemini-1.5")
            || lower.contains("gemini-2.0")
            || lower.contains("gemini-2.5")
            || lower.contains("gemini-3")
            || lower.contains("gemini-4") {
            return true
        }
        return lower.contains("gpt-4o-audio")
            || lower.contains("gpt-audio")
            || lower.contains("voxtral")
            || lower.contains("qwen2.5-omni")
            || lower.contains("qwen3-omni")
            || lower.contains("audio")
    }

    private static func heuristicSupportsVideo(for id: String) -> Bool {
        let lower = id.lowercased()
        if isImageGenerationModelID(id) {
            return false
        }
        if lower.contains("gemini-1.5")
            || lower.contains("gemini-2.0")
            || lower.contains("gemini-2.5")
            || lower.contains("gemini-3")
            || lower.contains("gemini-4") {
            return true
        }
        return lower.contains("nova-pro")
            || lower.contains("nova-lite")
            || lower.contains("nova-premier")
            || lower.contains("nova-2")
            || lower.contains("qwen2.5-vl")
            || lower.contains("qwen3-vl")
            || lower.contains("qwen2.5-omni")
            || lower.contains("qwen3-omni")
    }

    private static func heuristicSupportsDocuments(for id: String) -> Bool {
        let lower = id.lowercased()
        let bare = bareModelName(id)
        if isImageGenerationModelID(id) {
            return false
        }
        if bare == "o3-mini" || bare.hasPrefix("o3-mini-")
            || bare == "o1-mini" || bare.hasPrefix("o1-mini-")
            || bare == "o1-preview" {
            return false
        }
        return lower.contains("claude-3-5")
            || lower.contains("claude-3.5")
            || lower.contains("claude-3-7")
            || lower.contains("claude-3.7")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("claude-5")
            || lower.contains("gemini-1.5")
            || lower.contains("gemini-2.0")
            || lower.contains("gemini-2.5")
            || lower.contains("gemini-3")
            || lower.contains("gemini-4")
            || lower.contains("gpt-4o")
            || lower.contains("gpt-4.1")
            || lower.contains("gpt-5")
            || bare == "o3" || bare.hasPrefix("o3-")
            || bare == "o4" || bare.hasPrefix("o4-")
            || lower.contains("nova-pro")
            || lower.contains("nova-lite")
            || lower.contains("nova-premier")
            || lower.contains("nova-2")
            || lower.contains("grok-4")
    }

    private static func heuristicSupportsImageGeneration(for id: String) -> Bool {
        isImageGenerationModelID(id)
    }

    private static func heuristicSupportsTools(for id: String, provider: LCAgentProviderKind) -> Bool {
        if provider == .appleFoundationModels {
            return false
        }
        let bare = bareModelName(id)
        if bare == "o1-mini" || bare == "o1-preview" {
            return false
        }
        if isImageGenerationModelID(id) {
            return false
        }
        if bare.hasPrefix("gemma") && !bare.contains("functiongemma") {
            return false
        }
        return true
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int {
            return intVal
        }
        if let doubleVal = raw as? Double,
           doubleVal.isFinite,
           doubleVal >= -9223372036854775808.0,
           doubleVal < 9223372036854775808.0 {
            return Int(doubleVal)
        }
        if let num = raw as? NSNumber {
            return num.intValue
        }
        if let str = raw as? String {
            return Int(str.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let doubleVal = raw as? Double, doubleVal.isFinite {
            return doubleVal
        }
        if let intVal = raw as? Int {
            return Double(intVal)
        }
        if let num = raw as? NSNumber {
            let d = num.doubleValue
            return d.isFinite ? d : nil
        }
        if let str = raw as? String,
           let d = Double(str.trimmingCharacters(in: .whitespacesAndNewlines)),
           d.isFinite {
            return d
        }
        return nil
    }

    private static func defaultContextWindow(for modelID: String, provider: LCAgentProviderKind) -> Int {
        let lower = modelID.lowercased()
        if lower.contains("gemini") { return 1_048_576 }
        if lower.contains("gpt-4.1") { return 1_000_000 }
        if lower.contains("gpt-5") { return 400_000 }
        if lower.contains("nova") { return 300_000 }
        if lower.contains("grok-4") || lower.contains("codestral") { return 256_000 }
        if lower.contains("claude") || lower.contains("o3") || lower.contains("o4") { return 200_000 }
        if lower.contains("grok-3") { return 131_072 }
        if provider == .openAI || provider == .azureOpenAI { return 128_000 }
        return 128_000
    }

    /// Lightweight non-streaming probe used when `/models` returns 403/404/405/501
    /// (common on scoped API keys, legacy Azure deployments, proxies, and WAF-fronted gateways).
    private static func probeEndpointWithNonStreamingRequest(
        config: LCAgentProviderConfig,
        baseURL: URL,
        credential: ResolvedCredential,
        credentialOverride: LCAgentCredentialOverride? = nil
    ) async throws {
        let modelID = config.selectedModelID
        let endpoint: URL
        let body: [String: Any]

        switch config.activeWireFormat {
        case .openAIChat:
            endpoint = resolveOpenAIChatURL(baseURL: baseURL, provider: config.activeProvider)
            let usesCompletionTokens = isOpenAINativeReasoningModel(modelID)
            var openAIBody: [String: Any] = [
                "model": modelID,
                "stream": false,
                "messages": [
                    ["role": "user", "content": "Hi"]
                ]
            ]
            if usesCompletionTokens {
                openAIBody["max_completion_tokens"] = 16
            } else {
                openAIBody["max_tokens"] = 1
            }
            body = openAIBody

        case .openAIResponses:
            endpoint = resolveOpenAIResponsesURL(from: baseURL, provider: config.activeProvider)
            body = [
                "model": modelID,
                "stream": false,
                "store": false,
                "max_output_tokens": 16,
                "input": "Hi"
            ]

        case .claudeMessages:
            endpoint = resolveAnthropicMessagesURL(baseURL: baseURL)
            body = [
                "model": modelID,
                "max_tokens": 16,
                "stream": false,
                "messages": [
                    [
                        "role": "user",
                        "content": [
                            ["type": "text", "text": "Hi"]
                        ]
                    ]
                ]
            ]

        case .geminiNative:
            endpoint = try resolveGeminiGenerateURL(baseURL: baseURL, modelID: modelID)
            body = [
                "contents": [
                    [
                        "role": "user",
                        "parts": [
                            ["text": "Hi"]
                        ]
                    ]
                ],
                "generationConfig": [
                    "maxOutputTokens": 1
                ]
            ]

        case .awsBedrockConverse:
            _ = try await LCAgentBedrockClient.probeConverse(
                config: config,
                session: apiSession,
                credentialOverride: credentialOverride,
                extraHeaders: config.sanitizedExtraHeaders()
            )
            return

        case .appleOnDevice:
            return
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyRequestHeaders(to: &request, config: config, credential: credential, isStreaming: false)
        request.httpBody = try serializeJSON(body)

        _ = try await RetryingBackend.data(for: request, provider: config.activeProvider)
    }

    // MARK: - Unified Official-Standard Credential & Header Helpers

    private typealias ResolvedCredential = (mode: LCAgentAuthMode, headerName: String, secret: String?)

    private static func resolveOverrideOrKeychainSecret(
        overrideSecret: String?,
        keychainLoader: () -> String?
    ) -> String? {
        if let overrideSecret {
            let cleaned = LCAgentKeychain.sanitizeSecret(overrideSecret)
            return cleaned.isEmpty ? nil : cleaned
        }
        guard let stored = keychainLoader() else { return nil }
        let cleaned = LCAgentKeychain.sanitizeSecret(stored)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func resolveCredential(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride?
    ) async throws -> ResolvedCredential {
        switch config.activeProvider {
        case .anthropic:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: .anthropic) }
            ) else {
                throw LCAgentError.missingAPIKey(.anthropic)
            }
            return (mode: .xAPIKey, headerName: "x-api-key", secret: secret)

        case .openAI:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: .openAI) }
            ) else {
                throw LCAgentError.missingAPIKey(.openAI)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .deepSeek:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: .deepSeek) }
            ) else {
                throw LCAgentError.missingAPIKey(.deepSeek)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .openRouter:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: .openRouter) }
            ) else {
                throw LCAgentError.missingAPIKey(.openRouter)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .xAI:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: .xAI) }
            ) else {
                throw LCAgentError.missingAPIKey(.xAI)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .groq:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: .groq) }
            ) else {
                throw LCAgentError.missingAPIKey(.groq)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .mistral:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: .mistral) }
            ) else {
                throw LCAgentError.missingAPIKey(.mistral)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .gemini:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: .gemini) }
            ) else {
                throw LCAgentError.missingAPIKey(.gemini)
            }
            return (mode: .customHeader, headerName: "x-goog-api-key", secret: secret)

        case .azureOpenAI:
            let mode = credentialOverride?.authMode ?? config.azureAuthMode
            switch mode {
            case .none:
                return (mode: .none, headerName: "", secret: nil)
            case .bearer, .oauthPKCE:
                guard let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: .azureOpenAI) }
                ) else {
                    throw LCAgentError.missingAPIKey(.azureOpenAI)
                }
                return (mode: .bearer, headerName: "Authorization", secret: secret)
            case .customHeader, .xAPIKey, .awsSigV4:
                guard let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: .azureOpenAI) }
                ) else {
                    throw LCAgentError.missingAPIKey(.azureOpenAI)
                }
                let headerName = LCAgentKeychain.sanitizeHeaderName(
                    credentialOverride?.customHeaderName ?? "api-key",
                    fallback: "api-key"
                )
                return (mode: .customHeader, headerName: headerName, secret: secret)
            }

        case .awsBedrock:
            let mode = credentialOverride?.authMode ?? config.awsAuthMode
            if mode == .awsSigV4 {
                return (mode: .awsSigV4, headerName: "Authorization", secret: nil)
            }
            let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: .awsBedrock) }
            )
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .appleFoundationModels:
            return (mode: .none, headerName: "", secret: nil)

        case .custom:
            let mode = credentialOverride?.authMode ?? config.customAuthMode
            switch mode {
            case .none:
                return (mode: .none, headerName: "", secret: nil)

            case .oauthPKCE:
                let token: String?
                if let overrideSecret = credentialOverride?.secret {
                    let cleaned = LCAgentKeychain.sanitizeSecret(overrideSecret)
                    if !cleaned.isEmpty {
                        token = cleaned
                    } else {
                        token = await LCAgentOAuthAuthenticator.refreshAccessTokenIfNeeded(
                            config: config.oauthConfig,
                            account: "custom"
                        )
                    }
                } else {
                    token = await LCAgentOAuthAuthenticator.refreshAccessTokenIfNeeded(
                        config: config.oauthConfig,
                        account: "custom"
                    )
                }
                guard let token, !token.isEmpty else {
                    throw LCAgentError.oauthError(
                        "Not signed in with OAuth. Sign in or switch Authentication Mode to None."
                    )
                }
                return (mode: .oauthPKCE, headerName: "Authorization", secret: token)

            case .bearer:
                let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: .custom) }
                )
                return (mode: .bearer, headerName: "Authorization", secret: secret)

            case .xAPIKey:
                let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: .custom) }
                )
                return (mode: .xAPIKey, headerName: "x-api-key", secret: secret)

            case .customHeader:
                let headerName = LCAgentKeychain.sanitizeHeaderName(
                    credentialOverride?.customHeaderName ?? config.customAuthHeaderName,
                    fallback: "X-API-Key"
                )
                let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: .custom) }
                )
                return (mode: .customHeader, headerName: headerName, secret: secret)

            case .awsSigV4:
                return (mode: .awsSigV4, headerName: "Authorization", secret: nil)
            }
        }
    }

    private static func mergeAnthropicBetaHeader(_ existing: String?, adding additions: [String]) -> String {
        var ordered: [String] = []
        var seenLower: Set<String> = []

        func ingest(_ raw: String) {
            for token in raw.split(separator: ",") {
                let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                if seenLower.insert(cleaned.lowercased()).inserted {
                    ordered.append(cleaned)
                }
            }
        }

        if let existing {
            ingest(existing)
        }
        for item in additions {
            ingest(item)
        }
        return ordered.joined(separator: ",")
    }

    private static func applyRequestHeaders(
        to request: inout URLRequest,
        config: LCAgentProviderConfig,
        credential: ResolvedCredential,
        isStreaming: Bool,
        anthropicBetas: [String] = []
    ) {
        request.setValue(
            isStreaming ? "text/event-stream, application/json" : "application/json",
            forHTTPHeaderField: "Accept"
        )

        if config.activeWireFormat == .claudeMessages {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if !anthropicBetas.isEmpty {
                let merged = mergeAnthropicBetaHeader(
                    request.value(forHTTPHeaderField: "anthropic-beta"),
                    adding: anthropicBetas
                )
                if !merged.isEmpty {
                    request.setValue(merged, forHTTPHeaderField: "anthropic-beta")
                }
            }
        }

        if config.activeProvider == .openRouter {
            request.setValue("https://github.com/user01816362/LiveContainer", forHTTPHeaderField: "HTTP-Referer")
            request.setValue("LiveContainer Studio", forHTTPHeaderField: "X-Title")
        }

        if config.activeProvider == .openAI {
            let org = config.openAIOrganization.trimmingCharacters(in: .whitespacesAndNewlines)
            if !org.isEmpty {
                request.setValue(org, forHTTPHeaderField: "OpenAI-Organization")
            }
            let project = config.openAIProject.trimmingCharacters(in: .whitespacesAndNewlines)
            if !project.isEmpty {
                request.setValue(project, forHTTPHeaderField: "OpenAI-Project")
            }
        }

        if let secret = credential.secret, !secret.isEmpty {
            switch credential.mode {
            case .none, .awsSigV4:
                break
            case .bearer, .oauthPKCE:
                request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
            case .xAPIKey:
                request.setValue(secret, forHTTPHeaderField: "x-api-key")
            case .customHeader:
                let headerName = LCAgentKeychain.sanitizeHeaderName(credential.headerName, fallback: "X-API-Key")
                request.setValue(secret, forHTTPHeaderField: headerName)
            }
        }

        // Apply user-configured extra headers cleanly:
        // - Merge `anthropic-beta` comma-separated (deduplicated) rather than overwriting.
        // - Preserve existing `Content-Type` unless the user explicitly specified one.
        let extraHeaders = config.sanitizedExtraHeaders()
        for (rawName, rawValue) in extraHeaders {
            let trimmedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedValue.isEmpty else { continue }
            let lowerName = rawName.lowercased()
            if lowerName == "anthropic-beta" {
                let merged = mergeAnthropicBetaHeader(
                    request.value(forHTTPHeaderField: "anthropic-beta"),
                    adding: [trimmedValue]
                )
                if !merged.isEmpty {
                    request.setValue(merged, forHTTPHeaderField: "anthropic-beta")
                }
            } else if lowerName == "content-type" {
                request.setValue(trimmedValue, forHTTPHeaderField: "Content-Type")
            } else {
                request.setValue(trimmedValue, forHTTPHeaderField: rawName)
            }
        }
    }

    // MARK: - URLComponents-Based Idempotent URL Normalizers

    private static func normalizedBaseComponents(
        from baseURL: URL,
        stripSuffixes: [String]
    ) -> URLComponents {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        var path = components.path
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }

        let orderedSuffixes = stripSuffixes.sorted { $0.count > $1.count }
        var stripped = true
        while stripped {
            stripped = false
            let lower = path.lowercased()
            for suffix in orderedSuffixes {
                if lower.hasSuffix(suffix) {
                    path = String(path.dropLast(suffix.count))
                    while path.hasSuffix("/") {
                        path.removeLast()
                    }
                    stripped = true
                    break
                }
            }
        }

        // Deduplicate accidental /v1/v1 segments (case-insensitive).
        while let range = path.range(of: "/v1/v1", options: .caseInsensitive) {
            path.replaceSubrange(range, with: "/v1")
        }

        components.path = path
        return components
    }

    private static func pathEndsWithVersionSegment(_ path: String) -> Bool {
        let segments = path.split(separator: "/")
        guard let last = segments.last?.lowercased() else { return false }
        guard last.hasPrefix("v"), last.count >= 2 else { return false }
        return last.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func pathEndsWithGeminiVersionSegment(_ path: String) -> Bool {
        let segments = path.split(separator: "/")
        guard let last = segments.last?.lowercased() else { return false }
        if last == "v1" || last == "v1beta" || last == "v1alpha" {
            return true
        }
        guard last.hasPrefix("v"), last.count >= 2 else { return false }
        let rest = last.dropFirst()
        let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty else { return false }
        let tail = rest.dropFirst(digits.count)
        return tail.isEmpty || tail == "beta" || tail == "alpha"
    }

    private static func mergeQueryItems(
        _ existing: [URLQueryItem]?,
        setting updates: [(name: String, value: String?)]
    ) -> [URLQueryItem]? {
        var items = existing ?? []
        for (name, value) in updates {
            items.removeAll { $0.name == name }
            if let value {
                items.append(URLQueryItem(name: name, value: value))
            }
        }
        return items.isEmpty ? nil : items
    }

    static func resolveOpenAIBaseURL(baseURL: URL, provider: LCAgentProviderKind = .openAI) -> URL {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/chat/completions", "/responses", "/models", "/api/tags", "/api/chat"]
        )
        let lowerPath = components.path.lowercased()
        let hasAPIVersion = components.queryItems?.contains(where: { $0.name.lowercased() == "api-version" }) == true
        if provider == .azureOpenAI {
            if lowerPath.isEmpty {
                components.path = "/openai/v1"
            } else if lowerPath == "/openai" && !hasAPIVersion {
                components.path = "/openai/v1"
            }
            // Legacy /openai/deployments/<name> and /openai/v1 paths (plus ?api-version=...) stay intact.
        } else if components.path.isEmpty {
            components.path = "/v1"
        }
        return components.url ?? baseURL
    }

    static func resolveOpenAIChatURL(baseURL: URL, provider: LCAgentProviderKind = .openAI) -> URL {
        let normalized = resolveOpenAIBaseURL(baseURL: baseURL, provider: provider)
        guard var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else {
            return normalized
        }
        components.path += "/chat/completions"
        return components.url ?? normalized
    }

    static func resolveOpenAIResponsesURL(from baseURL: URL, provider: LCAgentProviderKind = .openAI) -> URL {
        let normalized = resolveOpenAIBaseURL(baseURL: baseURL, provider: provider)
        guard var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else {
            return normalized
        }
        components.path += "/responses"
        return components.url ?? normalized
    }

    static func resolveOpenAIModelsURL(baseURL: URL, provider: LCAgentProviderKind = .openAI) -> URL {
        let normalized = resolveOpenAIBaseURL(baseURL: baseURL, provider: provider)
        guard var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else {
            return normalized
        }
        components.path += "/models"
        return components.url ?? normalized
    }

    static func resolveOpenRouterKeyURL(baseURL: URL) -> URL {
        let normalized = resolveOpenAIBaseURL(baseURL: baseURL, provider: .openRouter)
        guard var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else {
            return normalized
        }
        components.path += "/key"
        return components.url ?? normalized
    }

    static func resolveOllamaTagsURL(baseURL: URL) -> URL {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/chat/completions", "/responses", "/models", "/api/tags", "/api/show", "/api/chat", "/api/v0/models", "/v1"]
        )
        components.path += "/api/tags"
        return components.url ?? baseURL
    }

    static func resolveOllamaShowURL(baseURL: URL) -> URL {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/chat/completions", "/responses", "/models", "/api/tags", "/api/show", "/api/chat", "/api/v0/models", "/v1"]
        )
        components.path += "/api/show"
        return components.url ?? baseURL
    }

    static func resolveLMStudioModelsURL(baseURL: URL) -> URL {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/chat/completions", "/responses", "/models", "/api/tags", "/api/show", "/api/chat", "/api/v0/models", "/v1"]
        )
        components.path += "/api/v0/models"
        return components.url ?? baseURL
    }

    private static func resolveAnthropicBaseComponents(baseURL: URL) -> URLComponents {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/messages", "/models"]
        )
        if !pathEndsWithVersionSegment(components.path) {
            components.path += "/v1"
        }
        return components
    }

    static func resolveAnthropicMessagesURL(baseURL: URL) -> URL {
        var components = resolveAnthropicBaseComponents(baseURL: baseURL)
        components.path += "/messages"
        return components.url ?? baseURL
    }

    static func resolveAnthropicModelsURL(
        baseURL: URL,
        limit: Int? = nil,
        afterID: String? = nil
    ) -> URL {
        var components = resolveAnthropicBaseComponents(baseURL: baseURL)
        components.path += "/models"
        var queryUpdates: [(String, String?)] = []
        if let limit {
            queryUpdates.append(("limit", String(limit)))
        }
        if let afterID, !afterID.isEmpty {
            queryUpdates.append(("after_id", afterID))
        } else if limit != nil {
            queryUpdates.append(("after_id", nil))
        }
        if !queryUpdates.isEmpty {
            components.queryItems = mergeQueryItems(components.queryItems, setting: queryUpdates)
        }
        return components.url ?? baseURL
    }

    private static func resolveGeminiBaseComponents(baseURL: URL) -> URLComponents {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        var path = components.path
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }

        if let modelsSlashRange = path.range(of: "/models/", options: .caseInsensitive) {
            path = String(path[..<modelsSlashRange.lowerBound])
        } else if path.lowercased().hasSuffix("/models") {
            path = String(path.dropLast("/models".count))
        }

        while path.hasSuffix("/") {
            path.removeLast()
        }

        // Preserve Vertex AI URLs (/v1/publishers/google/... or aiplatform.googleapis.com) without forcing /v1beta.
        let hostLower = components.host?.lowercased() ?? ""
        let pathLower = path.lowercased()
        let isVertexAI = hostLower.contains("aiplatform.googleapis.com") || pathLower.contains("/publishers/google")
        if isVertexAI {
            if !pathLower.contains("/publishers/google") {
                if path.isEmpty {
                    path = "/v1/publishers/google"
                } else {
                    path += "/publishers/google"
                }
            }
        } else if !pathEndsWithGeminiVersionSegment(path) {
            path += "/v1beta"
        }

        components.path = path
        return components
    }

    private static func encodedGeminiModelSegment(_ modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = trimmed.hasPrefix("models/") ? String(trimmed.dropFirst("models/".count)) : trimmed
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:?#[]@"))
        return bare.addingPercentEncoding(withAllowedCharacters: allowed) ?? bare
    }

    static func resolveGeminiStreamURL(baseURL: URL, modelID: String) throws -> URL {
        var components = resolveGeminiBaseComponents(baseURL: baseURL)
        let encodedModel = encodedGeminiModelSegment(modelID)
        let basePercentPath = components.percentEncodedPath
        components.percentEncodedPath = "\(basePercentPath)/models/\(encodedModel):streamGenerateContent"
        components.queryItems = mergeQueryItems(components.queryItems, setting: [("alt", "sse")])
        guard let url = components.url else {
            throw LCAgentError.invalidEndpointURL("Could not build Gemini endpoint URL for model '\(modelID)'.")
        }
        return url
    }

    static func resolveGeminiGenerateURL(baseURL: URL, modelID: String) throws -> URL {
        var components = resolveGeminiBaseComponents(baseURL: baseURL)
        let encodedModel = encodedGeminiModelSegment(modelID)
        let basePercentPath = components.percentEncodedPath
        components.percentEncodedPath = "\(basePercentPath)/models/\(encodedModel):generateContent"
        components.queryItems = mergeQueryItems(components.queryItems, setting: [("alt", nil)])
        guard let url = components.url else {
            throw LCAgentError.invalidEndpointURL("Could not build Gemini endpoint URL for model '\(modelID)'.")
        }
        return url
    }

    static func resolveGeminiModelsURL(
        baseURL: URL,
        pageSize: Int = 1000,
        pageToken: String? = nil
    ) -> URL {
        var components = resolveGeminiBaseComponents(baseURL: baseURL)
        components.path += "/models"
        let tokenValue = (pageToken?.isEmpty == false) ? pageToken : nil
        components.queryItems = mergeQueryItems(
            components.queryItems,
            setting: [
                ("pageSize", String(pageSize)),
                ("pageToken", tokenValue),
                ("alt", nil)
            ]
        )
        return components.url ?? baseURL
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
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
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

    private static func parseJSONArray(_ text: String) -> [[String: Any]]? {
        guard let data = text.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return nil
        }
        return array
    }

    // MARK: - Error Classification & HTML / WAF Sanitization

    static func sanitizeErrorBody(_ rawBody: String) -> (text: String, isHTML: Bool, isWAF: Bool) {
        let trimmed = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", false, false) }

        let lower = trimmed.lowercased()
        let wafSignals = [
            "cloudflare",
            "cf-ray",
            "just a moment",
            "attention required",
            "access denied",
            "enable javascript and cookies",
            "ray id",
            "ddos-guard",
            "incapsula",
            "akamai",
            "sucuri"
        ]
        let isWAF = wafSignals.contains(where: { lower.contains($0) })

        let isHTML = lower.contains("<!doctype")
            || lower.contains("<html")
            || lower.contains("<title")
            || (lower.contains("<body") && lower.contains("</body>"))

        guard isHTML else {
            return (trimmed, false, isWAF)
        }

        // Extract <title> if present.
        var extractedTitle = ""
        if let titleRegex = try? NSRegularExpression(pattern: #"(?is)<title[^>]*>(.*?)</title>"#) {
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if let match = titleRegex.firstMatch(in: trimmed, range: range),
               match.numberOfRanges > 1,
               let titleRange = Range(match.range(at: 1), in: trimmed) {
                extractedTitle = decodeBasicHTMLEntities(String(trimmed[titleRange]))
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Strip <script> and <style> blocks, then all remaining HTML tags.
        var stripped = trimmed
        for pattern in [#"(?is)<script[^>]*>.*?</script>"#, #"(?is)<style[^>]*>.*?</style>"#, #"(?is)<[^>]+>"#] {
            stripped = stripped.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        stripped = decodeBasicHTMLEntities(stripped)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let cleanText: String
        if !extractedTitle.isEmpty {
            cleanText = extractedTitle
        } else {
            cleanText = stripped
        }

        return (cleanText, true, isWAF)
    }

    private static func decodeBasicHTMLEntities(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }

    private static func responseHeaderValue(_ name: String, in headers: [AnyHashable: Any]?) -> String? {
        guard let headers else { return nil }
        let target = name.lowercased()
        for (key, value) in headers {
            if String(describing: key).lowercased() == target {
                let cleaned = String(describing: value).trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    return cleaned
                }
            }
        }
        return nil
    }

    private static func formatOpenRouterMetadataError(
        statusCode: Int,
        rawBody: String,
        fallbackMessage: String
    ) -> String? {
        guard let json = parseJSONObject(rawBody),
              let errDict = json["error"] as? [String: Any] else {
            return nil
        }

        let baseMessage = ((errDict["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? fallbackMessage
        let metadata = errDict["metadata"] as? [String: Any]

        var notes: [String] = []
        if let reasons = metadata?["reasons"] as? [String], !reasons.isEmpty {
            notes.append("reasons: \(reasons.joined(separator: ", "))")
        }
        if let providerName = (metadata?["provider_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !providerName.isEmpty {
            notes.append("upstream: \(providerName)")
        }
        if let rawDetail = (metadata?["raw"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDetail.isEmpty {
            let concise = rawDetail.count > 240 ? String(rawDetail.prefix(240)) + "…" : rawDetail
            if !baseMessage.localizedCaseInsensitiveContains(concise) {
                notes.append(concise)
            }
        }

        let suffix = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
        let lowerBase = baseMessage.lowercased()

        if statusCode == 402 {
            let prefix = (lowerBase.contains("credit") || lowerBase.contains("limit") || lowerBase.contains("afford"))
                ? ""
                : "OpenRouter credits exhausted or spending cap reached: "
            return LCAgentKeychain.scrubSecrets(from: "\(prefix)\(baseMessage)\(suffix)")
        }

        if statusCode == 403 {
            if let reasons = metadata?["reasons"] as? [String], !reasons.isEmpty {
                return LCAgentKeychain.scrubSecrets(
                    from: "OpenRouter moderation blocked request: \(baseMessage)\(suffix)"
                )
            }
            if !notes.isEmpty {
                return LCAgentKeychain.scrubSecrets(from: "\(baseMessage)\(suffix)")
            }
        }

        return nil
    }

    static func classifyProviderError(
        statusCode: Int,
        body rawBody: String,
        provider: LCAgentProviderKind? = nil,
        responseHeaders: [AnyHashable: Any]? = nil
    ) -> LCAgentError {
        let extractedJSON = extractJSONErrorMessage(from: rawBody)
        let sanitized: (text: String, isHTML: Bool, isWAF: Bool)
        if let extractedJSON {
            sanitized = (extractedJSON, false, false)
        } else {
            sanitized = sanitizeErrorBody(rawBody)
        }

        let scrubbed = LCAgentKeychain.scrubSecrets(from: sanitized.text)
        let truncated = scrubbed.count > 1_000 ? String(scrubbed.prefix(1_000)) + "…" : scrubbed
        let lower = truncated.lowercased()

        // OpenRouter HTTP 402 / 403 metadata diagnostics (credits exhausted, spending cap, moderation).
        if provider == .openRouter && (statusCode == 402 || statusCode == 403),
           let openRouterMessage = formatOpenRouterMetadataError(
               statusCode: statusCode,
               rawBody: rawBody,
               fallbackMessage: truncated
           ) {
            return .httpError(statusCode, openRouterMessage)
        }

        if statusCode == 403 {
            let cfRay = responseHeaderValue("cf-ray", in: responseHeaders)
            let serverHeader = responseHeaderValue("server", in: responseHeaders)?.lowercased()
            let isCloudflare = (cfRay != nil) || (serverHeader?.contains("cloudflare") == true)

            if isCloudflare
                && (extractedJSON == nil
                    || sanitized.isWAF
                    || sanitized.isHTML
                    || lower.contains("cloudflare")
                    || lower.contains("cf-aig")
                    || lower.contains("ai gateway")) {
                let rayTag = cfRay.map { " (cf-ray: \($0))" } ?? ""
                return .httpError(
                    403,
                    "Blocked by Cloudflare WAF / AI Gateway\(rayTag). Verify your URL, API key/auth header mode, or cf-aig-authorization header."
                )
            }

            if sanitized.isWAF
                || (sanitized.isHTML && (lower.contains("403") || lower.contains("forbidden") || lower.contains("denied") || lower.contains("moment"))) {
                return .httpError(
                    403,
                    "Blocked by endpoint firewall / WAF (HTTP 403). Verify your URL, API key/auth header mode, or network/VPN."
                )
            }
            let providerHint = provider.map { " for \($0.displayName)" } ?? ""
            if truncated.isEmpty {
                return .httpError(
                    403,
                    "Access forbidden\(providerHint). Check your API key permissions, billing/region, or Authentication Mode."
                )
            }
            if lower.contains("permission") || lower.contains("billing") || lower.contains("auth") {
                return .httpError(403, truncated)
            }
            return .httpError(
                403,
                "\(truncated) Check your API key permissions, billing/region, or Authentication Mode."
            )
        }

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

    private static func extractJSONErrorMessage(from rawBody: String) -> String? {
        guard let json = parseJSONObject(rawBody) else { return nil }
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
        if let detail = json["detail"] as? String, !detail.isEmpty {
            return detail
        }
        return nil
    }

    // MARK: - Smart Retry Policy (WAIT-vs-STOP) & Retrying HTTP Backend

    private enum LCRetryPolicy {
        static let maxRetries = 3
        static let maxRetryAfterSeconds: TimeInterval = 60.0
        static let retryableStatusCodes: Set<Int> = [408, 429, 500, 502, 503, 504, 529]
        static let retryableURLErrorCodes: Set<URLError.Code> = [
            .networkConnectionLost,
            .timedOut,
            .notConnectedToInternet
        ]

        enum WaitDecision: Sendable {
            case wait(TimeInterval?)
            case stopImmediately(message: String, retryAfter: TimeInterval)
        }

        /// Evaluates `retry-after-ms` and `retry-after` headers under the 60s WAIT-vs-STOP cap.
        /// Returns `.stopImmediately` if the server asks us to wait longer than 60s.
        static func evaluateWaitDecision(for response: HTTPURLResponse) -> WaitDecision {
            if let requestedSeconds = parseRetryAfterSeconds(from: response) {
                if requestedSeconds > maxRetryAfterSeconds {
                    return .stopImmediately(
                        message: formatLongRetryMessage(seconds: requestedSeconds),
                        retryAfter: requestedSeconds
                    )
                }
                return .wait(max(requestedSeconds, 0.25))
            }
            return .wait(nil)
        }

        /// Parses `retry-after-ms` first, then `retry-after` (float seconds OR RFC 7231 HTTP-date).
        static func parseRetryAfterSeconds(from response: HTTPURLResponse) -> TimeInterval? {
            if let msHeader = response.value(forHTTPHeaderField: "retry-after-ms") {
                let trimmed = msHeader.trimmingCharacters(in: .whitespacesAndNewlines)
                if let ms = Double(trimmed), ms.isFinite, ms >= 0 {
                    return ms / 1_000.0
                }
            }
            if let retryAfterHeader = response.value(forHTTPHeaderField: "Retry-After") {
                return parseRetryAfterValue(retryAfterHeader)
            }
            return nil
        }

        static func parseRetryAfterValue(_ header: String) -> TimeInterval? {
            let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let seconds = Double(trimmed), seconds.isFinite {
                return max(0, seconds)
            }
            let formats = [
                "EEE, dd MMM yyyy HH:mm:ss zzz",   // IMF-fixdate (RFC 7231)
                "EEEE, dd-MMM-yy HH:mm:ss zzz",    // RFC 850
                "EEE MMM d HH:mm:ss yyyy"          // ANSI C asctime
            ]
            for format in formats {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = format
                if let targetDate = formatter.date(from: trimmed) {
                    return max(0, targetDate.timeIntervalSinceNow)
                }
            }
            return nil
        }

        static func formatLongRetryMessage(seconds: TimeInterval) -> String {
            let totalMinutes = max(1, Int(ceil(seconds / 60.0)))
            if totalMinutes >= 120 {
                let hours = Int(round(seconds / 3_600.0))
                return "Rate limited — server requested retry after \(hours) hr."
            }
            return "Rate limited — server requested retry after \(totalMinutes) min."
        }

        static func exponentialBackoff(attempt: Int) -> TimeInterval {
            let base = pow(2.0, Double(max(0, attempt)))
            let jitter = Double.random(in: 0.0...0.5)
            return min(base + jitter, maxRetryAfterSeconds)
        }

        static func reasonDescription(forStatusCode statusCode: Int) -> String {
            switch statusCode {
            case 408:
                return "Request timeout (HTTP 408)"
            case 429:
                return "Rate limited (HTTP 429)"
            case 500:
                return "Provider server error (HTTP 500)"
            case 502:
                return "Bad gateway (HTTP 502)"
            case 503:
                return "Service unavailable (HTTP 503)"
            case 504:
                return "Gateway timeout (HTTP 504)"
            case 529:
                return "Provider overloaded (HTTP 529)"
            default:
                return "Transient error (HTTP \(statusCode))"
            }
        }

        static func reasonDescription(for urlError: URLError) -> String {
            switch urlError.code {
            case .timedOut:
                return "Connection timed out"
            case .networkConnectionLost:
                return "Network connection dropped"
            case .notConnectedToInternet:
                return "Waiting for network"
            default:
                return "Transient network error"
            }
        }

        static func retryableReason(for error: LCAgentError) -> String? {
            guard case .httpError(let statusCode, _) = error else { return nil }
            guard retryableStatusCodes.contains(statusCode) else { return nil }
            return reasonDescription(forStatusCode: statusCode)
        }
    }

    private enum RetryingBackend {
        /// Opens a single HTTP streaming attempt. Non-2xx retryable responses are converted into
        /// `RetryableStreamFailure` (respecting the 60s WAIT-vs-STOP cap) so `executeWithStreamRetry`
        /// can coordinate retries and emit `.retryStatus` events cleanly without multiplicative retries.
        static func openStreamOnce(
            for request: URLRequest,
            provider: LCAgentProviderKind? = nil
        ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
            try Task.checkCancellation()
            let (asyncBytes, response) = try await LCAgentLLMClient.apiSession.bytes(for: request)
            guard let httpResponse = response as? HTTPURLResponse else {
                throw LCAgentError.networkError("Received non-HTTP response from provider.")
            }

            if (200...299).contains(httpResponse.statusCode) {
                return (asyncBytes, httpResponse)
            }

            let errorBody = await collectErrorBody(from: asyncBytes, maxBytes: 16_384)
            let classified = LCAgentLLMClient.classifyProviderError(
                statusCode: httpResponse.statusCode,
                body: errorBody,
                provider: provider,
                responseHeaders: httpResponse.allHeaderFields
            )

            if LCRetryPolicy.retryableStatusCodes.contains(httpResponse.statusCode) {
                switch LCRetryPolicy.evaluateWaitDecision(for: httpResponse) {
                case .stopImmediately(let message, let retryAfter):
                    throw RetryableStreamFailure.stopImmediately(
                        .httpError(httpResponse.statusCode, message),
                        suggestedDelay: retryAfter
                    )
                case .wait(let suggestedDelay):
                    throw RetryableStreamFailure.transient(
                        underlying: classified,
                        suggestedDelay: suggestedDelay,
                        reason: LCRetryPolicy.reasonDescription(forStatusCode: httpResponse.statusCode)
                    )
                }
            }

            throw classified
        }

        static func data(
            for request: URLRequest,
            provider: LCAgentProviderKind? = nil
        ) async throws -> (Data, HTTPURLResponse) {
            var attempt = 0
            while true {
                try Task.checkCancellation()
                do {
                    let (data, response) = try await LCAgentLLMClient.apiSession.data(for: request)
                    guard let httpResponse = response as? HTTPURLResponse else {
                        throw LCAgentError.networkError("Received non-HTTP response from provider.")
                    }

                    if (200...299).contains(httpResponse.statusCode) {
                        return (data, httpResponse)
                    }

                    let errorBody = String(data: data, encoding: .utf8) ?? ""
                    if LCRetryPolicy.retryableStatusCodes.contains(httpResponse.statusCode) {
                        switch LCRetryPolicy.evaluateWaitDecision(for: httpResponse) {
                        case .stopImmediately(let message, _):
                            throw LCAgentError.httpError(httpResponse.statusCode, message)
                        case .wait(let suggestedDelay):
                            if attempt < LCRetryPolicy.maxRetries {
                                let delay = suggestedDelay ?? LCRetryPolicy.exponentialBackoff(attempt: attempt)
                                attempt += 1
                                try await Task.sleep(for: .seconds(delay))
                                continue
                            }
                        }
                    }

                    throw LCAgentLLMClient.classifyProviderError(
                        statusCode: httpResponse.statusCode,
                        body: errorBody,
                        provider: provider,
                        responseHeaders: httpResponse.allHeaderFields
                    )
                } catch let error as URLError {
                    if error.code == .cancelled {
                        throw LCAgentError.cancelled
                    }
                    if LCRetryPolicy.retryableURLErrorCodes.contains(error.code),
                       attempt < LCRetryPolicy.maxRetries {
                        let delay = LCRetryPolicy.exponentialBackoff(attempt: attempt)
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
    }
}
