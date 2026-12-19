//
//  LCAgentBedrockClient.swift
//  LiveContainerSwiftUI
//
//  Native AWS Bedrock Converse / ConverseStream client, Control Plane model discovery
//  (Inference Profiles + Foundation Models), and zero-dependency Swift 6 incremental
//  AWS Binary EventStream (`application/vnd.amazon.eventstream`) decoder with pure-Swift IEEE CRC32.
//

import Foundation

// MARK: - AWS Binary EventStream Errors, Frame & Incremental Decoder

enum LCAgentBedrockEventStreamError: LocalizedError, Equatable, Sendable {
    case invalidFrameLength(UInt32)
    case invalidHeadersLength(UInt32, totalLength: UInt32)
    case preludeCRCMismatch(expected: UInt32, actual: UInt32)
    case messageCRCMismatch(expected: UInt32, actual: UInt32)
    case malformedHeader(String)
    case unsupportedHeaderValueType(UInt8)
    case truncatedFrame(remainingBytes: Int)

    var errorDescription: String? {
        switch self {
        case .invalidFrameLength(let length):
            return "Invalid AWS EventStream frame length: \(length) bytes."
        case .invalidHeadersLength(let headersLength, let totalLength):
            return "Invalid AWS EventStream headers length (\(headersLength)) for frame length \(totalLength)."
        case .preludeCRCMismatch(let expected, let actual):
            return String(
                format: "AWS EventStream prelude CRC32 mismatch (expected 0x%08X, actual 0x%08X).",
                expected,
                actual
            )
        case .messageCRCMismatch(let expected, let actual):
            return String(
                format: "AWS EventStream message CRC32 mismatch (expected 0x%08X, actual 0x%08X).",
                expected,
                actual
            )
        case .malformedHeader(let detail):
            return "Malformed AWS EventStream header: \(detail)"
        case .unsupportedHeaderValueType(let rawType):
            return "Unsupported AWS EventStream header value type: \(rawType)."
        case .truncatedFrame(let remainingBytes):
            return "AWS EventStream ended with \(remainingBytes) trailing byte(s) of an incomplete frame."
        }
    }
}

struct LCAgentBedrockEventStreamFrame: Equatable, Sendable {
    let headers: [String: String]
    let payload: Data

    init(headers: [String: String], payload: Data) {
        self.headers = headers
        self.payload = payload
    }

    var messageType: String? { headers[":message-type"] }
    var eventType: String? { headers[":event-type"] }
    var exceptionType: String? { headers[":exception-type"] }
    var contentType: String? { headers[":content-type"] }
    var errorCode: String? { headers[":error-code"] }
    var errorMessage: String? { headers[":error-message"] }
}

/// Incremental, zero-dependency decoder for AWS Binary EventStream (`application/vnd.amazon.eventstream`).
/// Supports arbitrary chunk boundaries (including 1-byte increments) and verifies IEEE 802.3 CRC32
/// checksums on both the 8-byte prelude and the full message in pure Swift.
struct LCAgentBedrockEventStreamDecoder: Sendable {
    static let minimumFrameBytes: UInt32 = 16
    static let maximumFrameBytes: UInt32 = 16 * 1024 * 1024

    private struct ValidatedPrelude: Sendable {
        let totalLength: Int
        let headersLength: Int
    }

    private var buffer: [UInt8] = []
    private var readOffset: Int = 0
    private var validatedPrelude: ValidatedPrelude? = nil

    init() {}

    var bufferedByteCount: Int {
        buffer.count - readOffset
    }

    var hasIncompleteData: Bool {
        bufferedByteCount > 0
    }

    /// Appends a single byte and returns a decoded frame if one just completed.
    mutating func append(_ byte: UInt8) throws -> LCAgentBedrockEventStreamFrame? {
        buffer.append(byte)
        return try decodeNextFrame()
    }

    /// Appends a chunk of bytes and returns all complete frames decoded from the stream.
    mutating func append(_ chunk: Data) throws -> [LCAgentBedrockEventStreamFrame] {
        guard !chunk.isEmpty else { return [] }
        buffer.reserveCapacity(buffer.count + chunk.count)
        buffer.append(contentsOf: chunk)

        var frames: [LCAgentBedrockEventStreamFrame] = []
        while let frame = try decodeNextFrame() {
            frames.append(frame)
        }
        return frames
    }

    /// Validates that no partial frame bytes remain buffered at EOF.
    func finish() throws {
        let remaining = bufferedByteCount
        if remaining > 0 {
            throw LCAgentBedrockEventStreamError.truncatedFrame(remainingBytes: remaining)
        }
    }

    /// Computes standard IEEE 802.3 CRC32 (ISO 3309 / GZIP / zlib polynomial 0xEDB88320) over `data`.
    static func ieeeCRC32(_ data: Data) -> UInt32 {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return 0
            }
            return computeCRC32(base: base, count: rawBuffer.count)
        }
    }

    // MARK: Private Frame Parsing

    private static let crc32Table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 {
                if (c & 1) != 0 {
                    c = 0xEDB88320 ^ (c >> 1)
                } else {
                    c >>= 1
                }
            }
            table[i] = c
        }
        return table
    }()

    private static func ieeeCRC32(_ slice: ArraySlice<UInt8>) -> UInt32 {
        guard !slice.isEmpty else { return 0 }
        return slice.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            return computeCRC32(base: base, count: buf.count)
        }
    }

    private static func computeCRC32(base: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        let table = crc32Table
        for i in 0..<count {
            let idx = Int((crc ^ UInt32(base[i])) & 0xFF)
            crc = table[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    private mutating func decodeNextFrame() throws -> LCAgentBedrockEventStreamFrame? {
        let available = buffer.count - readOffset

        if validatedPrelude == nil {
            guard available >= 12 else { return nil }

            let totalLength = readUInt32BE(at: readOffset)
            guard totalLength >= Self.minimumFrameBytes && totalLength <= Self.maximumFrameBytes else {
                throw LCAgentBedrockEventStreamError.invalidFrameLength(totalLength)
            }

            let headersLength = readUInt32BE(at: readOffset + 4)
            guard headersLength <= totalLength - Self.minimumFrameBytes else {
                throw LCAgentBedrockEventStreamError.invalidHeadersLength(
                    headersLength,
                    totalLength: totalLength
                )
            }

            let expectedPreludeCRC = readUInt32BE(at: readOffset + 8)
            let actualPreludeCRC = Self.ieeeCRC32(buffer[readOffset..<(readOffset + 8)])
            guard actualPreludeCRC == expectedPreludeCRC else {
                throw LCAgentBedrockEventStreamError.preludeCRCMismatch(
                    expected: expectedPreludeCRC,
                    actual: actualPreludeCRC
                )
            }

            validatedPrelude = ValidatedPrelude(
                totalLength: Int(totalLength),
                headersLength: Int(headersLength)
            )
        }

        guard let prelude = validatedPrelude, available >= prelude.totalLength else {
            return nil
        }

        let frameStart = readOffset
        let frameEnd = frameStart + prelude.totalLength
        let messageCRCStart = frameEnd - 4
        let expectedMessageCRC = readUInt32BE(at: messageCRCStart)
        let actualMessageCRC = Self.ieeeCRC32(buffer[frameStart..<messageCRCStart])

        validatedPrelude = nil

        guard actualMessageCRC == expectedMessageCRC else {
            throw LCAgentBedrockEventStreamError.messageCRCMismatch(
                expected: expectedMessageCRC,
                actual: actualMessageCRC
            )
        }

        let headersStart = frameStart + 12
        let headersEnd = headersStart + prelude.headersLength
        let headers = try parseHeaders(from: headersStart, to: headersEnd)
        let payload = Data(buffer[headersEnd..<messageCRCStart])

        readOffset = frameEnd
        compactBufferIfNeeded()

        return LCAgentBedrockEventStreamFrame(headers: headers, payload: payload)
    }

    private mutating func compactBufferIfNeeded() {
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 4_096 && readOffset * 2 >= buffer.count {
            buffer.removeFirst(readOffset)
            readOffset = 0
        }
    }

    private func parseHeaders(from start: Int, to end: Int) throws -> [String: String] {
        var headers: [String: String] = [:]
        var cursor = start

        while cursor < end {
            let nameLength = Int(buffer[cursor])
            cursor += 1

            guard nameLength > 0, cursor + nameLength <= end else {
                throw LCAgentBedrockEventStreamError.malformedHeader(
                    "Header name length \(nameLength) out of bounds."
                )
            }

            guard let name = String(bytes: buffer[cursor..<(cursor + nameLength)], encoding: .utf8) else {
                throw LCAgentBedrockEventStreamError.malformedHeader("Header name is not valid UTF-8.")
            }
            cursor += nameLength

            guard cursor < end else {
                throw LCAgentBedrockEventStreamError.malformedHeader("Missing value type for header '\(name)'.")
            }

            let valueType = buffer[cursor]
            cursor += 1

            switch valueType {
            case 0: // Bool true (0 bytes)
                headers[name] = "true"

            case 1: // Bool false (0 bytes)
                headers[name] = "false"

            case 2: // Byte (1 byte)
                guard cursor + 1 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated byte header '\(name)'.")
                }
                let value = Int8(bitPattern: buffer[cursor])
                cursor += 1
                headers[name] = String(value)

            case 3: // Short (2 bytes, big-endian)
                guard cursor + 2 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated short header '\(name)'.")
                }
                let value = Int16(bitPattern: readUInt16BE(at: cursor))
                cursor += 2
                headers[name] = String(value)

            case 4: // Int (4 bytes, big-endian)
                guard cursor + 4 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated int header '\(name)'.")
                }
                let value = Int32(bitPattern: readUInt32BE(at: cursor))
                cursor += 4
                headers[name] = String(value)

            case 5: // Long (8 bytes, big-endian)
                guard cursor + 8 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated long header '\(name)'.")
                }
                let value = Int64(bitPattern: readUInt64BE(at: cursor))
                cursor += 8
                headers[name] = String(value)

            case 6: // Byte array (2-byte length + N bytes)
                guard cursor + 2 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated bytes length for header '\(name)'.")
                }
                let byteLen = Int(readUInt16BE(at: cursor))
                cursor += 2
                guard cursor + byteLen <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated bytes payload for header '\(name)'.")
                }
                let bytesData = Data(buffer[cursor..<(cursor + byteLen)])
                cursor += byteLen
                headers[name] = bytesData.base64EncodedString()

            case 7: // UTF-8 String (2-byte length + N bytes)
                guard cursor + 2 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated string length for header '\(name)'.")
                }
                let stringLen = Int(readUInt16BE(at: cursor))
                cursor += 2
                guard cursor + stringLen <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated string payload for header '\(name)'.")
                }
                guard let value = String(bytes: buffer[cursor..<(cursor + stringLen)], encoding: .utf8) else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Header '\(name)' string is not valid UTF-8.")
                }
                cursor += stringLen
                headers[name] = value

            case 8: // Timestamp (8 bytes, big-endian epoch milliseconds)
                guard cursor + 8 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated timestamp header '\(name)'.")
                }
                let epochMillis = Int64(bitPattern: readUInt64BE(at: cursor))
                cursor += 8
                headers[name] = String(epochMillis)

            case 9: // UUID (16 bytes)
                guard cursor + 16 <= end else {
                    throw LCAgentBedrockEventStreamError.malformedHeader("Truncated UUID header '\(name)'.")
                }
                let uuid = formatUUID(at: cursor)
                cursor += 16
                headers[name] = uuid

            default:
                throw LCAgentBedrockEventStreamError.unsupportedHeaderValueType(valueType)
            }
        }

        return headers
    }

    private func readUInt16BE(at index: Int) -> UInt16 {
        (UInt16(buffer[index]) << 8) | UInt16(buffer[index + 1])
    }

    private func readUInt32BE(at index: Int) -> UInt32 {
        (UInt32(buffer[index]) << 24)
            | (UInt32(buffer[index + 1]) << 16)
            | (UInt32(buffer[index + 2]) << 8)
            | UInt32(buffer[index + 3])
    }

    private func readUInt64BE(at index: Int) -> UInt64 {
        (UInt64(readUInt32BE(at: index)) << 32) | UInt64(readUInt32BE(at: index + 4))
    }

    private func formatUUID(at index: Int) -> String {
        let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
        var chars: [UInt8] = []
        chars.reserveCapacity(36)
        for offset in 0..<16 {
            if offset == 4 || offset == 6 || offset == 8 || offset == 10 {
                chars.append(0x2D) // '-'
            }
            let byte = buffer[index + offset]
            chars.append(hexDigits[Int(byte >> 4)])
            chars.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: chars, as: UTF8.self)
    }
}

// MARK: - Native AWS Bedrock Client

enum LCAgentBedrockClient {
    private static let bedrockService = "bedrock"
    private static let maxRetries = 3
    private static let maxRetryAfterSeconds: TimeInterval = 60.0
    private static let retryableStatusCodes: Set<Int> = [429, 502, 503, 529]
    private static let retryableURLErrorCodes: Set<URLError.Code> = [
        .networkConnectionLost,
        .timedOut,
        .notConnectedToInternet
    ]
    private static let reservedRequestHeaders: Set<String> = [
        "host",
        "content-length",
        "transfer-encoding",
        "connection",
        "authorization",
        "x-amz-date",
        "x-amz-content-sha256",
        "x-amz-security-token"
    ]

    private enum ResolvedAuth: Sendable {
        case bearer(String)
        case awsSigV4(LCAgentAWSCredentials)

        var mode: LCAgentAuthMode {
            switch self {
            case .bearer: return .bearer
            case .awsSigV4: return .awsSigV4
            }
        }
    }

    private enum ActiveBlockState {
        case text(String)
        case reasoning(text: String, signature: String, redactedContent: String)
        case toolUse(id: String, name: String, inputJSON: String)
    }

    // MARK: 1. ConverseStream

    static func streamConverse(
        config: LCAgentProviderConfig,
        session: URLSession,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        extraHeaders: [String: String],
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation
    ) async throws {
        try await streamConverse(
            config: config,
            session: session,
            systemPrompt: systemPrompt,
            messages: messages,
            tools: tools,
            credentialOverride: nil,
            extraHeaders: extraHeaders,
            continuation: continuation
        )
    }

    static func streamConverse(
        config: LCAgentProviderConfig,
        session: URLSession,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition],
        credentialOverride: LCAgentCredentialOverride?,
        extraHeaders: [String: String],
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation
    ) async throws {
        try Task.checkCancellation()

        let region = try resolveValidatedRegion(config: config, credentialOverride: credentialOverride)
        let modelID = config.selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else {
            throw LCAgentError.invalidEndpointURL("AWS Bedrock model ID cannot be empty.")
        }

        let auth = try resolveAuth(config: config, credentialOverride: credentialOverride)
        let encodedModelID = LCAgentAWSSigV4.awsURIEncode(modelID, encodeSlash: true)
        let wirePath = "/model/\(encodedModelID)/converse-stream"
        let endpoint = try buildBedrockURL(
            host: "bedrock-runtime.\(region).amazonaws.com",
            wirePercentEncodedPath: wirePath,
            queryParameters: []
        )

        let bodyObject = buildConverseRequestBody(
            config: config,
            modelID: modelID,
            systemPrompt: systemPrompt,
            messages: messages,
            tools: tools
        )
        let bodyData = try serializeJSON(bodyObject)

        let (asyncBytes, _) = try await executeRetryingBytes(
            session: session,
            region: region,
            modelID: modelID,
            authMode: auth.mode,
            continuation: continuation
        ) {
            try buildSignedRequest(
                url: endpoint,
                method: "POST",
                wirePercentEncodedPath: wirePath,
                body: bodyData,
                region: region,
                auth: auth,
                extraHeaders: extraHeaders,
                acceptHeader: "application/vnd.amazon.eventstream",
                timeoutInterval: 180
            )
        }

        var decoder = LCAgentBedrockEventStreamDecoder()
        var blocksByIndex: [Int: ActiveBlockState] = [:]
        var finalizedBlocks: [Int: LCAgentContentBlock] = [:]
        var usage = LCAgentTokenUsage()
        var stopReason = "end_turn"
        var sawMessageStop = false
        var didEmitCompleted = false

        func finalizeBlock(at index: Int) {
            guard let active = blocksByIndex[index] else { return }
            switch active {
            case .text(let text):
                if !text.isEmpty {
                    finalizedBlocks[index] = .text(text)
                }
            case .reasoning(let text, let signature, let redactedContent):
                let resolvedText = text.isEmpty ? nil : text
                let resolvedSignature = signature.isEmpty ? nil : signature
                let resolvedOpaque = redactedContent.isEmpty ? nil : redactedContent
                if resolvedText != nil || resolvedSignature != nil || resolvedOpaque != nil {
                    finalizedBlocks[index] = .providerReasoning(
                        provider: "bedrock_reasoning",
                        text: resolvedText,
                        signature: resolvedSignature,
                        opaqueData: resolvedOpaque
                    )
                }
            case .toolUse(let id, let name, let inputJSON):
                let trimmed = inputJSON.trimmingCharacters(in: .whitespacesAndNewlines)
                finalizedBlocks[index] = .toolUse(
                    LCAgentToolCall(
                        id: id,
                        name: name,
                        inputJSON: trimmed.isEmpty ? "{}" : trimmed
                    )
                )
            }
        }

        func finalizeTurn() {
            guard !didEmitCompleted else { return }
            didEmitCompleted = true

            for index in blocksByIndex.keys where finalizedBlocks[index] == nil {
                finalizeBlock(at: index)
            }

            let orderedBlocks = finalizedBlocks.keys.sorted().compactMap { finalizedBlocks[$0] }
            continuation.yield(
                .completedTurn(
                    blocks: orderedBlocks,
                    usage: usage,
                    stopReason: stopReason
                )
            )
        }

        func handleFrame(_ frame: LCAgentBedrockEventStreamFrame) throws {
            let messageType = frame.messageType?.lowercased() ?? "event"

            if messageType == "exception" || messageType == "error" {
                let rawErrorType = frame.exceptionType ?? frame.errorCode ?? "BedrockStreamException"
                let payloadText = String(decoding: frame.payload, as: UTF8.self)
                let fallbackMessage = frame.errorMessage ?? payloadText
                let statusCode = statusCodeForBedrockException(rawErrorType)
                throw classifyBedrockError(
                    statusCode: statusCode,
                    errorTypeHeader: rawErrorType,
                    rawBody: fallbackMessage.isEmpty ? rawErrorType : fallbackMessage,
                    region: region,
                    modelID: modelID,
                    authMode: auth.mode
                )
            }

            guard let eventType = frame.eventType, !eventType.isEmpty else {
                return
            }

            // Defensive check in case AWS surfaces an exception name in :event-type.
            if eventType.lowercased().hasSuffix("exception") {
                let payloadText = String(decoding: frame.payload, as: UTF8.self)
                throw classifyBedrockError(
                    statusCode: statusCodeForBedrockException(eventType),
                    errorTypeHeader: eventType,
                    rawBody: payloadText.isEmpty ? eventType : payloadText,
                    region: region,
                    modelID: modelID,
                    authMode: auth.mode
                )
            }

            let json = parseJSONObject(frame.payload) ?? [:]

            switch eventType {
            case "messageStart":
                break

            case "contentBlockStart":
                let index = intValue(json["contentBlockIndex"]) ?? blocksByIndex.count
                guard let start = json["start"] as? [String: Any] else { return }

                if let toolUse = start["toolUse"] as? [String: Any] {
                    let rawID = (toolUse["toolUseId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let id = (rawID?.isEmpty == false) ? rawID! : "tooluse_\(index)_\(UUID().uuidString.prefix(8))"
                    let name = (toolUse["name"] as? String) ?? "unknown_tool"
                    blocksByIndex[index] = .toolUse(id: id, name: name, inputJSON: "")
                    continuation.yield(.toolInputDelta(id: id, name: name, partialJSON: ""))
                } else if let text = start["text"] as? String {
                    blocksByIndex[index] = .text(text)
                    if !text.isEmpty {
                        continuation.yield(.textDelta(text))
                    }
                } else if let reasoning = start["reasoningContent"] as? [String: Any] {
                    let initialText = (reasoning["text"] as? String) ?? ""
                    let initialSignature = (reasoning["signature"] as? String) ?? ""
                    let initialRedacted = (reasoning["redactedContent"] as? String) ?? ""
                    blocksByIndex[index] = .reasoning(
                        text: initialText,
                        signature: initialSignature,
                        redactedContent: initialRedacted
                    )
                    if !initialText.isEmpty {
                        continuation.yield(.thinkingDelta(initialText))
                    }
                }

            case "contentBlockDelta":
                let index = intValue(json["contentBlockIndex"]) ?? max(0, blocksByIndex.count - 1)
                guard let delta = json["delta"] as? [String: Any] else { return }

                if let textDelta = delta["text"] as? String {
                    if case .text(let existing) = blocksByIndex[index] {
                        blocksByIndex[index] = .text(existing + textDelta)
                    } else {
                        blocksByIndex[index] = .text(textDelta)
                    }
                    if !textDelta.isEmpty {
                        continuation.yield(.textDelta(textDelta))
                    }
                }

                if let reasoningDelta = delta["reasoningContent"] as? [String: Any] {
                    var currentText = ""
                    var currentSignature = ""
                    var currentRedacted = ""
                    if case .reasoning(let t, let s, let r) = blocksByIndex[index] {
                        currentText = t
                        currentSignature = s
                        currentRedacted = r
                    }

                    if let thoughtChunk = reasoningDelta["text"] as? String {
                        currentText.append(thoughtChunk)
                        if !thoughtChunk.isEmpty {
                            continuation.yield(.thinkingDelta(thoughtChunk))
                        }
                    }
                    if let signatureChunk = reasoningDelta["signature"] as? String, !signatureChunk.isEmpty {
                        currentSignature.append(signatureChunk)
                    }
                    if let redactedChunk = reasoningDelta["redactedContent"] as? String, !redactedChunk.isEmpty {
                        currentRedacted.append(redactedChunk)
                    }

                    blocksByIndex[index] = .reasoning(
                        text: currentText,
                        signature: currentSignature,
                        redactedContent: currentRedacted
                    )
                }

                if let toolUseDelta = delta["toolUse"] as? [String: Any] {
                    let partial: String
                    if let inputString = toolUseDelta["input"] as? String {
                        partial = inputString
                    } else if let inputObject = toolUseDelta["input"],
                              let serialized = serializeCompactJSONString(inputObject) {
                        partial = serialized
                    } else {
                        partial = ""
                    }

                    if case .toolUse(let id, let name, let existing) = blocksByIndex[index] {
                        blocksByIndex[index] = .toolUse(id: id, name: name, inputJSON: existing + partial)
                        if !partial.isEmpty {
                            continuation.yield(.toolInputDelta(id: id, name: name, partialJSON: partial))
                        }
                    } else if !partial.isEmpty {
                        let fallbackID = "tooluse_\(index)_\(UUID().uuidString.prefix(8))"
                        blocksByIndex[index] = .toolUse(id: fallbackID, name: "unknown_tool", inputJSON: partial)
                        continuation.yield(.toolInputDelta(id: fallbackID, name: "unknown_tool", partialJSON: partial))
                    }
                }

            case "contentBlockStop":
                if let index = intValue(json["contentBlockIndex"]) {
                    finalizeBlock(at: index)
                }

            case "messageStop":
                sawMessageStop = true
                if let reason = json["stopReason"] as? String, !reason.isEmpty {
                    stopReason = reason
                }

            case "metadata":
                if let rawUsage = json["usage"] as? [String: Any] {
                    let uncachedInput = intValue(rawUsage["inputTokens"]) ?? 0
                    if let output = intValue(rawUsage["outputTokens"]) {
                        usage.outputTokens = output
                    }
                    let cacheRead = intValue(rawUsage["cacheReadInputTokens"]) ?? usage.cacheReadTokens
                    let cacheWrite = intValue(rawUsage["cacheWriteInputTokens"]) ?? usage.cacheWriteTokens
                    usage.cacheReadTokens = cacheRead
                    usage.cacheWriteTokens = cacheWrite
                    usage.cachedTokens = cacheRead
                    let totalPrompt = uncachedInput + cacheRead + cacheWrite
                    if totalPrompt > 0 {
                        usage.inputTokens = totalPrompt
                    }
                }

            default:
                break
            }
        }

        do {
            for try await byte in asyncBytes {
                try Task.checkCancellation()
                if let frame = try decoder.append(byte) {
                    try handleFrame(frame)
                }
            }
            if !sawMessageStop {
                try decoder.finish()
            }
        } catch let error as LCAgentBedrockEventStreamError {
            throw LCAgentError.networkError(
                LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            )
        } catch is CancellationError {
            throw LCAgentError.cancelled
        } catch let error as LCAgentError {
            throw error
        } catch let error as URLError where error.code == .cancelled {
            throw LCAgentError.cancelled
        } catch {
            throw LCAgentError.networkError(
                LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            )
        }

        finalizeTurn()
    }

    // MARK: 2. Control Plane Model Discovery (Inference Profiles + Foundation Models)

    static func fetchModels(
        config: LCAgentProviderConfig,
        session: URLSession,
        credentialOverride: LCAgentCredentialOverride? = nil,
        extraHeaders: [String: String] = [:]
    ) async throws -> [LCAgentModelOption] {
        try Task.checkCancellation()

        let region = try resolveValidatedRegion(config: config, credentialOverride: credentialOverride)
        let auth = try resolveAuth(config: config, credentialOverride: credentialOverride)
        let controlHost = "bedrock.\(region).amazonaws.com"

        var profileModels: [LCAgentModelOption] = []
        var foundationModels: [LCAgentModelOption] = []
        var profilesError: Error? = nil
        var foundationError: Error? = nil

        // Step 1: Fetch active Cross-Region / System Inference Profiles (up to 3 pages).
        do {
            profileModels = try await fetchInferenceProfiles(
                host: controlHost,
                region: region,
                auth: auth,
                session: session,
                extraHeaders: extraHeaders
            )
        } catch is CancellationError {
            throw LCAgentError.cancelled
        } catch LCAgentError.cancelled {
            throw LCAgentError.cancelled
        } catch {
            profilesError = error
        }

        // Step 2: Fetch ON_DEMAND text-streaming Foundation Models.
        do {
            foundationModels = try await fetchFoundationModels(
                host: controlHost,
                region: region,
                auth: auth,
                session: session,
                extraHeaders: extraHeaders
            )
        } catch is CancellationError {
            throw LCAgentError.cancelled
        } catch LCAgentError.cancelled {
            throw LCAgentError.cancelled
        } catch {
            foundationError = error
        }

        // Merge Inference Profiles first, then ON_DEMAND foundation models, deduplicating by ID.
        if profilesError == nil || foundationError == nil {
            let merged = deduplicateModels(profileModels + foundationModels)
            return merged
        }

        // Both calls failed: throw the clearest diagnostic Bedrock error.
        if let selected = chooseClearestError(primary: profilesError, secondary: foundationError) {
            throw selected
        }
        return []
    }

    // MARK: 3. Lightweight Converse Probe

    static func probeConverse(
        config: LCAgentProviderConfig,
        session: URLSession,
        credentialOverride: LCAgentCredentialOverride? = nil,
        extraHeaders: [String: String] = [:]
    ) async throws -> String {
        try Task.checkCancellation()

        let region = try resolveValidatedRegion(config: config, credentialOverride: credentialOverride)
        let modelID = config.selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelID.isEmpty else {
            throw LCAgentError.invalidEndpointURL("AWS Bedrock model ID cannot be empty.")
        }

        let auth = try resolveAuth(config: config, credentialOverride: credentialOverride)
        let encodedModelID = LCAgentAWSSigV4.awsURIEncode(modelID, encodeSlash: true)
        let wirePath = "/model/\(encodedModelID)/converse"
        let endpoint = try buildBedrockURL(
            host: "bedrock-runtime.\(region).amazonaws.com",
            wirePercentEncodedPath: wirePath,
            queryParameters: []
        )

        let body: [String: Any] = [
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["text": "Hi"]
                    ]
                ]
            ],
            "inferenceConfig": [
                "maxTokens": 16
            ]
        ]
        let bodyData = try serializeJSON(body)

        _ = try await executeRetryingData(
            session: session,
            region: region,
            modelID: modelID,
            authMode: auth.mode
        ) {
            try buildSignedRequest(
                url: endpoint,
                method: "POST",
                wirePercentEncodedPath: wirePath,
                body: bodyData,
                region: region,
                auth: auth,
                extraHeaders: extraHeaders,
                acceptHeader: "application/json",
                timeoutInterval: 30
            )
        }

        return "Connected to AWS Bedrock (\(region)) via Converse probe."
    }

    // MARK: - Converse Request Construction

    private static func buildConverseRequestBody(
        config: LCAgentProviderConfig,
        modelID: String,
        systemPrompt: String,
        messages: [LCAgentMessage],
        tools: [LCAgentToolDefinition]
    ) -> [String: Any] {
        let cachingEnabled = config.enableAnthropicPromptCaching && supportsCachePoint(modelID)
        var body: [String: Any] = [:]

        // 1. System prompt (split static prefix before cachePoint so volatile runtime context never busts cache)
        if !systemPrompt.isEmpty {
            let marker = LCAgentLLMClient.runtimeContextSplitMarker
            var systemBlocks: [[String: Any]] = []
            if let range = systemPrompt.range(of: marker) {
                let stable = String(systemPrompt[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let dynamic = String(systemPrompt[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !stable.isEmpty {
                    systemBlocks.append(["text": stable])
                    if cachingEnabled {
                        systemBlocks.append(["cachePoint": ["type": "default"]])
                    }
                }
                if !dynamic.isEmpty {
                    systemBlocks.append(["text": dynamic])
                }
            } else {
                systemBlocks.append(["text": systemPrompt])
                if cachingEnabled {
                    systemBlocks.append(["cachePoint": ["type": "default"]])
                }
            }
            if !systemBlocks.isEmpty {
                body["system"] = systemBlocks
            }
        }

        // 2. Messages (strict alternating user / assistant turns)
        let hasTools = !tools.isEmpty
        body["messages"] = buildConverseMessages(
            messages,
            includeToolBlocks: hasTools,
            enableCachePoint: cachingEnabled
        )

        // 3. Tool definitions
        if hasTools {
            var toolSpecs: [[String: Any]] = tools.map { tool in
                var schema = tool.inputSchema.mapValues { $0.toFoundationObject() }
                if schema["type"] == nil {
                    schema["type"] = "object"
                }
                return [
                    "toolSpec": [
                        "name": tool.name,
                        "description": tool.description.isEmpty ? tool.name : tool.description,
                        "inputSchema": [
                            "json": schema
                        ]
                    ]
                ]
            }
            if config.enableAnthropicPromptCaching && supportsToolCachePoint(modelID) && !toolSpecs.isEmpty {
                toolSpecs.append(["cachePoint": ["type": "default"]])
            }
            body["toolConfig"] = [
                "tools": toolSpecs,
                "toolChoice": ["auto": [String: Any]()]
            ]
        }

        // 4. Thinking / Reasoning & inferenceConfig
        let (maxTokens, additionalFields) = buildInferenceAndAdditionalFields(
            modelID: modelID,
            config: config,
            messages: messages
        )

        body["inferenceConfig"] = [
            "maxTokens": maxTokens
        ]

        if let additionalFields, !additionalFields.isEmpty {
            body["additionalModelRequestFields"] = additionalFields
        }

        return body
    }

    private static func buildInferenceAndAdditionalFields(
        modelID: String,
        config: LCAgentProviderConfig,
        messages: [LCAgentMessage]
    ) -> (maxTokens: Int, additionalModelRequestFields: [String: Any]?) {
        guard config.enableThinking && !config.reasoningEffort.isDisabled else {
            return (8_192, nil)
        }

        let lower = modelID.lowercased()

        // Claude 4.6 / 4.7 / 4.8 / 5.x+ adaptive thinking.
        // In .auto mode, omit output_config so Bedrock/Claude dynamically adjusts thinking depth.
        if LCAgentLLMClient.isAnthropicAdaptiveThinkingModel(modelID) {
            var fields: [String: Any] = [
                "thinking": [
                    "type": "adaptive"
                ]
            ]
            if let effort = config.reasoningEffort.anthropicAdaptiveEffort(forModel: modelID) {
                fields["output_config"] = ["effort": effort]
            }
            let maxTokens = max(16_384, min(64_000, config.reasoningEffort.anthropicBudgetTokens + 8_192))
            return (maxTokens, fields)
        }

        // Legacy Claude 3.7 / 4.0 / 4.1 / 4.5 budgeted extended thinking (maxTokens strictly > budget_tokens)
        if lower.contains("claude-3-7")
            || lower.contains("claude-3.7")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4") {
            let resolvedEffort = LCAgentLLMClient.effectiveReasoningEffort(config: config, messages: messages)
            guard !resolvedEffort.isDisabled else {
                return (8_192, nil)
            }
            let requestedBudget = max(1_024, resolvedEffort.anthropicBudgetTokens)
            let budget = min(requestedBudget, 56_000)
            let maxTokens = min(64_000, max(16_384, budget + 8_192))
            return (
                maxTokens,
                [
                    "thinking": [
                        "type": "enabled",
                        "budget_tokens": budget
                    ]
                ]
            )
        }

        // Amazon Nova reasoning models
        if lower.contains("amazon.nova") && lower.contains("reasoning") {
            let resolvedEffort = LCAgentLLMClient.effectiveReasoningEffort(config: config, messages: messages)
            guard !resolvedEffort.isDisabled else {
                return (8_192, nil)
            }
            let effort = novaReasoningEffort(for: resolvedEffort)
            return (
                16_384,
                [
                    "reasoning_config": [
                        "type": "enabled",
                        "maxReasoningEffort": effort
                    ]
                ]
            )
        }

        return (8_192, nil)
    }

    private static func novaReasoningEffort(for effort: LCAgentReasoningEffort) -> String {
        switch effort {
        case .off, .minimal, .low:
            return "low"
        case .auto, .medium:
            return "medium"
        case .high, .xhigh, .max:
            return "high"
        }
    }

    private static func buildConverseMessages(
        _ messages: [LCAgentMessage],
        includeToolBlocks: Bool,
        enableCachePoint: Bool
    ) -> [[String: Any]] {
        var result: [[String: Any]] = []

        func appendTurn(role: String, blocks: [[String: Any]]) {
            guard !blocks.isEmpty else { return }
            if var last = result.last,
               let lastRole = last["role"] as? String,
               lastRole == role,
               var existing = last["content"] as? [[String: Any]] {
                existing.append(contentsOf: blocks)
                last["content"] = existing
                result[result.count - 1] = last
            } else {
                result.append([
                    "role": role,
                    "content": blocks
                ])
            }
        }

        for message in messages {
            let targetRole: String = (message.role == .assistant) ? "assistant" : "user"
            var mappedBlocks: [[String: Any]] = []

            for block in message.blocks {
                switch block {
                case .text(let text):
                    if !text.isEmpty {
                        mappedBlocks.append(["text": text])
                    }

                case .thinking:
                    // Omit unsigned local thinking blocks; Bedrock requires cryptographic signatures or redacted bytes.
                    break

                case .providerReasoning(let provider, let text, let signature, let opaqueData):
                    guard targetRole == "assistant" else { break }
                    if provider == "anthropic_redacted" {
                        if let opaqueData, !opaqueData.isEmpty {
                            mappedBlocks.append([
                                "reasoningContent": [
                                    "redactedContent": opaqueData
                                ]
                            ])
                        }
                    } else if provider == "bedrock_reasoning" {
                        if let opaqueData, !opaqueData.isEmpty {
                            mappedBlocks.append([
                                "reasoningContent": [
                                    "redactedContent": opaqueData
                                ]
                            ])
                        } else if let text, !text.isEmpty,
                                  let signature, !signature.isEmpty {
                            mappedBlocks.append([
                                "reasoningContent": [
                                    "reasoningText": [
                                        "text": text,
                                        "signature": signature
                                    ]
                                ]
                            ])
                        }
                    } else if provider == "anthropic_thinking" {
                        if let text, !text.isEmpty,
                           let signature, !signature.isEmpty {
                            mappedBlocks.append([
                                "reasoningContent": [
                                    "reasoningText": [
                                        "text": text,
                                        "signature": signature
                                    ]
                                ]
                            ])
                        }
                    }

                case .image(let dataBase64, let mimeType, let caption):
                    if !dataBase64.isEmpty {
                        mappedBlocks.append([
                            "image": [
                                "format": bedrockImageFormat(mimeType),
                                "source": [
                                    "bytes": dataBase64
                                ]
                            ]
                        ])
                    }
                    if let caption = caption?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !caption.isEmpty {
                        mappedBlocks.append(["text": caption])
                    }

                case .toolUse(let call):
                    if includeToolBlocks {
                        let parsedInput = parseJSONObject(call.inputJSON) ?? [:]
                        mappedBlocks.append([
                            "toolUse": [
                                "toolUseId": call.id,
                                "name": call.name,
                                "input": parsedInput
                            ]
                        ])
                    } else {
                        let summary = "[Tool Call \(call.name): \(call.inputJSON)]"
                        mappedBlocks.append(["text": summary])
                    }

                case .toolResult(let payload):
                    if includeToolBlocks {
                        var resultContent: [[String: Any]] = []
                        if !payload.content.isEmpty {
                            resultContent.append(["text": payload.content])
                        }
                        if let imageBase64 = payload.imageBase64, !imageBase64.isEmpty {
                            resultContent.append([
                                "image": [
                                    "format": sniffBase64ImageFormat(imageBase64),
                                    "source": [
                                        "bytes": imageBase64
                                    ]
                                ]
                            ])
                        }
                        if resultContent.isEmpty {
                            resultContent.append([
                                "text": payload.isError ? "Tool execution failed." : "OK"
                            ])
                        }

                        // Tool results must ALWAYS live in a user-role turn.
                        if targetRole == "user" {
                            mappedBlocks.append([
                                "toolResult": [
                                    "toolUseId": payload.toolUseId,
                                    "content": resultContent,
                                    "status": payload.isError ? "error" : "success"
                                ]
                            ])
                        } else {
                            appendTurn(role: targetRole, blocks: mappedBlocks)
                            mappedBlocks.removeAll(keepingCapacity: true)
                            appendTurn(role: "user", blocks: [[
                                "toolResult": [
                                    "toolUseId": payload.toolUseId,
                                    "content": resultContent,
                                    "status": payload.isError ? "error" : "success"
                                ]
                            ]])
                        }
                    } else {
                        let summary = "[Tool Result \(payload.name): \(payload.content)]"
                        mappedBlocks.append(["text": summary])
                    }
                }
            }

            appendTurn(role: targetRole, blocks: mappedBlocks)
        }

        // Bedrock Converse requires the conversation to begin with a user turn.
        if let firstRole = result.first?["role"] as? String, firstRole != "user" {
            result.insert(
                [
                    "role": "user",
                    "content": [["text": "Continue."]]
                ],
                at: 0
            )
        }

        // Place a prompt-caching checkpoint on the penultimate user turn when enabled & supported.
        if enableCachePoint {
            let userIndices = result.indices.filter { index in
                (result[index]["role"] as? String) == "user"
            }
            if userIndices.count >= 2 {
                let penultimateUserIndex = userIndices[userIndices.count - 2]
                if var content = result[penultimateUserIndex]["content"] as? [[String: Any]],
                   !content.isEmpty {
                    content.append(["cachePoint": ["type": "default"]])
                    result[penultimateUserIndex]["content"] = content
                }
            }
        }

        return result
    }

    private static func bedrockImageFormat(_ mimeType: String) -> String {
        let lower = mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("png") { return "png" }
        if lower.contains("gif") { return "gif" }
        if lower.contains("webp") { return "webp" }
        if lower.contains("jpeg") || lower.contains("jpg") { return "jpeg" }
        return "jpeg"
    }

    private static func sniffBase64ImageFormat(_ base64: String) -> String {
        let trimmed = base64.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/9j/") { return "jpeg" }
        if trimmed.hasPrefix("iVBOR") { return "png" }
        if trimmed.hasPrefix("R0lGOD") { return "gif" }
        if trimmed.hasPrefix("UklGR") { return "webp" }
        return "png"
    }

    private static func supportsCachePoint(_ modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("claude-opus-4")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("claude-3-7")
            || lower.contains("claude-3.7")
            || lower.contains("claude-3-5-haiku")
            || lower.contains("claude-3-5-sonnet-20241022")
            || lower.contains("amazon.nova")
    }

    private static func supportsToolCachePoint(_ modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("claude-opus-4")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("claude-3-7")
            || lower.contains("claude-3.7")
            || lower.contains("claude-3-5-haiku")
            || lower.contains("claude-3-5-sonnet-20241022")
    }

    // MARK: - Control Plane Helpers

    private static func fetchInferenceProfiles(
        host: String,
        region: String,
        auth: ResolvedAuth,
        session: URLSession,
        extraHeaders: [String: String]
    ) async throws -> [LCAgentModelOption] {
        var collected: [LCAgentModelOption] = []
        var nextToken: String? = nil
        var seenTokens: Set<String> = []
        let wirePath = "/inference-profiles"

        for _ in 0..<3 {
            try Task.checkCancellation()

            var queryParams: [(String, String)] = [("maxResults", "100")]
            if let nextToken, !nextToken.isEmpty {
                queryParams.append(("nextToken", nextToken))
            }

            let url = try buildBedrockURL(
                host: host,
                wirePercentEncodedPath: wirePath,
                queryParameters: queryParams
            )

            let (data, _) = try await executeRetryingData(
                session: session,
                region: region,
                modelID: "",
                authMode: auth.mode
            ) {
                try buildSignedRequest(
                    url: url,
                    method: "GET",
                    wirePercentEncodedPath: wirePath,
                    body: Data(),
                    region: region,
                    auth: auth,
                    extraHeaders: extraHeaders,
                    acceptHeader: "application/json",
                    timeoutInterval: 30
                )
            }

            guard let root = parseJSONObject(data) else {
                break
            }

            if let summaries = root["inferenceProfileSummaries"] as? [[String: Any]] {
                for item in summaries {
                    if let status = item["status"] as? String,
                       status.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() != "ACTIVE" {
                        continue
                    }

                    guard let rawID = item["inferenceProfileId"] as? String else { continue }
                    let profileID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !profileID.isEmpty, !isNonTextGenerationModel(profileID) else { continue }

                    let rawName = (item["inferenceProfileName"] as? String)?
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayName = (rawName?.isEmpty == false) ? rawName! : profileID

                    collected.append(
                        LCAgentModelOption(
                            id: profileID,
                            displayName: displayName,
                            provider: .awsBedrock,
                            contextWindow: inferContextWindow(for: profileID),
                            supportsThinking: inferSupportsThinking(for: profileID),
                            supportsVision: inferSupportsVision(for: profileID),
                            supportsText: true,
                            supportsAudio: inferSupportsAudio(for: profileID),
                            supportsVideo: inferSupportsVideo(for: profileID),
                            supportsDocuments: inferSupportsDocuments(for: profileID),
                            supportsImageGeneration: false,
                            supportsTools: inferSupportsTools(for: profileID)
                        )
                    )
                }
            }

            guard let token = (root["nextToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !token.isEmpty,
                  seenTokens.insert(token).inserted else {
                break
            }
            nextToken = token
        }

        return collected
    }

    private static func fetchFoundationModels(
        host: String,
        region: String,
        auth: ResolvedAuth,
        session: URLSession,
        extraHeaders: [String: String]
    ) async throws -> [LCAgentModelOption] {
        try Task.checkCancellation()

        let wirePath = "/foundation-models"
        let url = try buildBedrockURL(
            host: host,
            wirePercentEncodedPath: wirePath,
            queryParameters: [("byOutputModality", "TEXT")]
        )

        let (data, _) = try await executeRetryingData(
            session: session,
            region: region,
            modelID: "",
            authMode: auth.mode
        ) {
            try buildSignedRequest(
                url: url,
                method: "GET",
                wirePercentEncodedPath: wirePath,
                body: Data(),
                region: region,
                auth: auth,
                extraHeaders: extraHeaders,
                acceptHeader: "application/json",
                timeoutInterval: 30
            )
        }

        guard let root = parseJSONObject(data),
              let summaries = root["modelSummaries"] as? [[String: Any]] else {
            return []
        }

        var models: [LCAgentModelOption] = []
        models.reserveCapacity(summaries.count)

        for item in summaries {
            guard let rawID = item["modelId"] as? String else { continue }
            let modelID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !modelID.isEmpty, !isNonTextGenerationModel(modelID) else { continue }

            // Require ON_DEMAND inference support and streaming != false.
            let inferenceTypes = (item["inferenceTypesSupported"] as? [String] ?? [])
                .map { $0.uppercased() }
            guard inferenceTypes.contains("ON_DEMAND") else { continue }
            if let streamingSupported = item["responseStreamingSupported"] as? Bool, !streamingSupported {
                continue
            }

            let providerName = (item["providerName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let modelName = (item["modelName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let displayName: String
            if !modelName.isEmpty && !providerName.isEmpty
                && !modelName.lowercased().hasPrefix(providerName.lowercased()) {
                displayName = "\(providerName) \(modelName)"
            } else if !modelName.isEmpty {
                displayName = modelName
            } else {
                displayName = modelID
            }

            let inputModalities = (item["inputModalities"] as? [String] ?? [])
                .map { $0.uppercased() }
            let supportsText = inputModalities.isEmpty ? true : inputModalities.contains("TEXT")
            let supportsVision = inputModalities.contains("IMAGE") || inferSupportsVision(for: modelID)
            let supportsVideo = inputModalities.contains("VIDEO") || inferSupportsVideo(for: modelID)
            let supportsDocuments = inputModalities.contains("DOCUMENT") || inferSupportsDocuments(for: modelID)
            let supportsAudio = inputModalities.contains("SPEECH")
                || inputModalities.contains("AUDIO")
                || inferSupportsAudio(for: modelID)
            let supportsTools = inferSupportsTools(for: modelID)

            models.append(
                LCAgentModelOption(
                    id: modelID,
                    displayName: displayName,
                    provider: .awsBedrock,
                    contextWindow: inferContextWindow(for: modelID),
                    supportsThinking: inferSupportsThinking(for: modelID),
                    supportsVision: supportsVision,
                    supportsText: supportsText,
                    supportsAudio: supportsAudio,
                    supportsVideo: supportsVideo,
                    supportsDocuments: supportsDocuments,
                    supportsImageGeneration: false,
                    supportsTools: supportsTools
                )
            )
        }

        return models
    }

    private static func isNonTextGenerationModel(_ modelID: String) -> Bool {
        let lower = modelID.lowercased()
        let excluded = [
            "embed",
            "rerank",
            "nova-canvas",
            "nova-reel",
            "nova-sonic",
            "stable-",
            "sdxl",
            "titan-image",
            "twelvelabs"
        ]
        return excluded.contains(where: { lower.contains($0) })
    }

    private static func inferContextWindow(for modelID: String) -> Int {
        let lower = modelID.lowercased()
        if lower.contains("nova-premier") || lower.contains("llama4") || lower.contains("llama-4") {
            return 1_000_000
        }
        if lower.contains("nova-pro") || lower.contains("nova-lite") || lower.contains("nova-2") {
            return 300_000
        }
        if lower.contains("jamba") {
            return 256_000
        }
        if lower.contains("claude") {
            return 200_000
        }
        if lower.contains("nova-micro")
            || lower.contains("llama3")
            || lower.contains("deepseek")
            || lower.contains("mistral")
            || lower.contains("command-r")
            || lower.contains("qwen") {
            return 128_000
        }
        return 128_000
    }

    private static func inferSupportsThinking(for modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("claude-opus-4")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("claude-5")
            || lower.contains("claude-3-7")
            || lower.contains("claude-3.7")
            || lower.contains("deepseek.r1")
            || lower.contains("deepseek-r1")
            || lower.contains("reasoning")
            || lower.contains("thinking")
            || lower.contains("nova-2")
            || lower.contains("qwen3")
    }

    private static func inferSupportsVision(for modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("claude-3")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("claude-5")
            || lower.contains("nova-pro")
            || lower.contains("nova-lite")
            || lower.contains("nova-premier")
            || lower.contains("nova-2")
            || lower.contains("llama3-2-11b")
            || lower.contains("llama3-2-90b")
            || lower.contains("llama4")
            || lower.contains("llama-4")
            || lower.contains("pixtral")
            || lower.contains("vision")
    }

    private static func inferSupportsVideo(for modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("nova-pro")
            || lower.contains("nova-lite")
            || lower.contains("nova-premier")
            || lower.contains("nova-2")
    }

    private static func inferSupportsDocuments(for modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("claude-3-5")
            || lower.contains("claude-3.5")
            || lower.contains("claude-3-7")
            || lower.contains("claude-3.7")
            || lower.contains("claude-sonnet-4")
            || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4")
            || lower.contains("claude-4")
            || lower.contains("claude-5")
            || lower.contains("nova-pro")
            || lower.contains("nova-lite")
            || lower.contains("nova-premier")
            || lower.contains("nova-2")
            || lower.contains("cohere.command")
            || lower.contains("mistral")
    }

    private static func inferSupportsAudio(for modelID: String) -> Bool {
        let lower = modelID.lowercased()
        return lower.contains("nova-2-omni")
            || lower.contains("speech")
            || lower.contains("audio")
    }

    private static func inferSupportsTools(for modelID: String) -> Bool {
        let lower = modelID.lowercased()
        if lower.contains("titan-text-lite") || lower.contains("titan-text-express") {
            return false
        }
        return true
    }

    private static func deduplicateModels(_ models: [LCAgentModelOption]) -> [LCAgentModelOption] {
        var seen: Set<String> = []
        var unique: [LCAgentModelOption] = []
        unique.reserveCapacity(models.count)
        for model in models {
            if seen.insert(model.id).inserted {
                unique.append(model)
            }
        }
        return unique
    }

    private static func chooseClearestError(primary: Error?, secondary: Error?) -> Error? {
        guard let primary else { return secondary }
        guard let secondary else { return primary }

        let primaryKind = LCAgentError.classifyErrorKind(from: primary)
        let secondaryKind = LCAgentError.classifyErrorKind(from: secondary)

        if primaryKind == .auth && secondaryKind != .auth {
            return primary
        }
        if secondaryKind == .auth && primaryKind != .auth {
            return secondary
        }
        return primary
    }

    // MARK: - Region, Auth, URL & Request Signing Helpers

    private static func resolveValidatedRegion(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride?
    ) throws -> String {
        let candidate: String
        if let overrideRegion = credentialOverride?.awsRegion?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideRegion.isEmpty {
            candidate = overrideRegion.lowercased()
        } else {
            candidate = config.normalizedAWSRegion.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        let isValid = !candidate.isEmpty
            && candidate.count <= 64
            && !candidate.hasPrefix("-")
            && !candidate.hasSuffix("-")
            && !candidate.contains("--")
            && candidate.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                    || (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                    || scalar.value == 0x2D // -
            }

        guard isValid else {
            throw LCAgentError.invalidEndpointURL(
                "Invalid AWS region '\(candidate)'. Use a region code such as us-east-1 or eu-west-1."
            )
        }
        return candidate
    }

    private static func resolveAuth(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride?
    ) throws -> ResolvedAuth {
        let mode = credentialOverride?.authMode ?? config.awsAuthMode

        switch mode {
        case .awsSigV4:
            let stored = LCAgentKeychain.loadAWSCredentials()
            let rawAccessKey = credentialOverride?.awsAccessKeyID ?? stored?.accessKeyID ?? ""
            let rawSecretKey = credentialOverride?.awsSecretAccessKey ?? stored?.secretAccessKey ?? ""

            let accessKeyID = LCAgentKeychain.sanitizeSecret(rawAccessKey)
            let secretAccessKey = LCAgentKeychain.sanitizeSecret(rawSecretKey)
            guard !accessKeyID.isEmpty, !secretAccessKey.isEmpty else {
                throw LCAgentError.missingAPIKey(.awsBedrock)
            }

            let sessionToken: String?
            if let overrideSession = credentialOverride?.awsSessionToken {
                let cleaned = LCAgentKeychain.sanitizeSecret(overrideSession)
                sessionToken = cleaned.isEmpty ? nil : cleaned
            } else if let storedSession = stored?.sessionToken {
                let cleaned = LCAgentKeychain.sanitizeSecret(storedSession)
                sessionToken = cleaned.isEmpty ? nil : cleaned
            } else {
                sessionToken = nil
            }

            return .awsSigV4(
                LCAgentAWSCredentials(
                    accessKeyID: accessKeyID,
                    secretAccessKey: secretAccessKey,
                    sessionToken: sessionToken
                )
            )

        case .bearer:
            let secret: String?
            if let overrideSecret = credentialOverride?.secret {
                let cleaned = LCAgentKeychain.sanitizeSecret(overrideSecret)
                secret = cleaned.isEmpty ? nil : cleaned
            } else if let stored = LCAgentKeychain.loadAPIKey(for: .awsBedrock) {
                let cleaned = LCAgentKeychain.sanitizeSecret(stored)
                secret = cleaned.isEmpty ? nil : cleaned
            } else {
                secret = nil
            }
            guard let secret, !secret.isEmpty else {
                throw LCAgentError.missingAPIKey(.awsBedrock)
            }
            return .bearer(secret)

        default:
            // Graceful fallback if an unrelated auth mode was left on config.
            if let stored = LCAgentKeychain.loadAPIKey(for: .awsBedrock), !stored.isEmpty {
                return .bearer(stored)
            }
            if let creds = LCAgentKeychain.loadAWSCredentials() {
                return .awsSigV4(
                    LCAgentAWSCredentials(
                        accessKeyID: creds.accessKeyID,
                        secretAccessKey: creds.secretAccessKey,
                        sessionToken: creds.sessionToken
                    )
                )
            }
            throw LCAgentError.missingAPIKey(.awsBedrock)
        }
    }

    private static func buildBedrockURL(
        host: String,
        wirePercentEncodedPath: String,
        queryParameters: [(String, String)]
    ) throws -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.percentEncodedPath = wirePercentEncodedPath

        if !queryParameters.isEmpty {
            let encodedQuery = queryParameters
                .map { name, value in
                    "\(LCAgentAWSSigV4.awsURIEncode(name, encodeSlash: true))=\(LCAgentAWSSigV4.awsURIEncode(value, encodeSlash: true))"
                }
                .joined(separator: "&")
            components.percentEncodedQuery = encodedQuery
        }

        guard let url = components.url else {
            throw LCAgentError.invalidEndpointURL(
                "Could not build AWS Bedrock URL for host '\(host)' and path '\(wirePercentEncodedPath)'."
            )
        }
        return url
    }

    private static func buildSignedRequest(
        url: URL,
        method: String,
        wirePercentEncodedPath: String,
        body: Data,
        region: String,
        auth: ResolvedAuth,
        extraHeaders: [String: String],
        acceptHeader: String,
        timeoutInterval: TimeInterval
    ) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeoutInterval
        request.setValue(acceptHeader, forHTTPHeaderField: "Accept")
        if !body.isEmpty || method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

        // Apply sanitized extra headers while protecting AWS auth / framing headers.
        for (rawName, rawValue) in extraHeaders {
            let name = LCAgentKeychain.sanitizeHeaderName(rawName, fallback: "")
            guard !name.isEmpty else { continue }
            let lower = name.lowercased()
            if reservedRequestHeaders.contains(lower) { continue }
            let cleanedValue = String(
                rawValue.unicodeScalars.filter { scalar in
                    scalar != "\r" && scalar != "\n" && !CharacterSet.controlCharacters.contains(scalar)
                }
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedValue.isEmpty else { continue }
            request.setValue(cleanedValue, forHTTPHeaderField: name)
        }

        switch auth {
        case .bearer(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        case .awsSigV4(let credentials):
            try LCAgentAWSSigV4.sign(
                request: &request,
                wirePercentEncodedPath: wirePercentEncodedPath,
                body: body,
                region: region,
                service: bedrockService,
                credentials: credentials
            )
        }

        return request
    }

    // MARK: - Retrying HTTP Helpers (Fresh SigV4 Re-Signing Per Attempt)

    private static func executeRetryingBytes(
        session: URLSession,
        region: String,
        modelID: String,
        authMode: LCAgentAuthMode,
        continuation: AsyncThrowingStream<LCAgentStreamEvent, Error>.Continuation,
        makeRequest: () throws -> URLRequest
    ) async throws -> (URLSession.AsyncBytes, HTTPURLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let request = try makeRequest()
            do {
                let (asyncBytes, response) = try await session.bytes(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw LCAgentError.networkError("Received non-HTTP response from AWS Bedrock.")
                }

                if (200...299).contains(httpResponse.statusCode) {
                    return (asyncBytes, httpResponse)
                }

                let errorBody = await collectErrorBody(from: asyncBytes, maxBytes: 16_384)
                let errorTypeHeader = httpResponse.value(forHTTPHeaderField: "x-amzn-errortype")

                if retryableStatusCodes.contains(httpResponse.statusCode), attempt < maxRetries {
                    let delay = retryDelay(for: httpResponse, attempt: attempt)
                    attempt += 1
                    let reason = httpResponse.statusCode == 429
                        ? "AWS Bedrock throttled request (HTTP 429)"
                        : "AWS Bedrock temporary error (HTTP \(httpResponse.statusCode))"
                    continuation.yield(
                        .retryStatus(attempt: attempt, delaySeconds: delay, reason: reason)
                    )
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }

                throw classifyBedrockError(
                    statusCode: httpResponse.statusCode,
                    errorTypeHeader: errorTypeHeader,
                    rawBody: errorBody,
                    region: region,
                    modelID: modelID,
                    authMode: authMode
                )
            } catch let error as URLError {
                if error.code == .cancelled {
                    throw LCAgentError.cancelled
                }
                if retryableURLErrorCodes.contains(error.code), attempt < maxRetries {
                    let delay = exponentialBackoff(attempt: attempt)
                    attempt += 1
                    continuation.yield(
                        .retryStatus(
                            attempt: attempt,
                            delaySeconds: delay,
                            reason: "Transient network error while contacting AWS Bedrock"
                        )
                    )
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }
                throw LCAgentError.networkError(
                    LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                )
            }
        }
    }

    private static func executeRetryingData(
        session: URLSession,
        region: String,
        modelID: String,
        authMode: LCAgentAuthMode,
        makeRequest: () throws -> URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            let request = try makeRequest()
            do {
                let (data, response) = try await session.data(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw LCAgentError.networkError("Received non-HTTP response from AWS Bedrock.")
                }

                if (200...299).contains(httpResponse.statusCode) {
                    return (data, httpResponse)
                }

                let errorBody = String(data: data, encoding: .utf8) ?? ""
                let errorTypeHeader = httpResponse.value(forHTTPHeaderField: "x-amzn-errortype")

                if retryableStatusCodes.contains(httpResponse.statusCode), attempt < maxRetries {
                    let delay = retryDelay(for: httpResponse, attempt: attempt)
                    attempt += 1
                    try await Task.sleep(for: .seconds(delay))
                    continue
                }

                throw classifyBedrockError(
                    statusCode: httpResponse.statusCode,
                    errorTypeHeader: errorTypeHeader,
                    rawBody: errorBody,
                    region: region,
                    modelID: modelID,
                    authMode: authMode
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
                throw LCAgentError.networkError(
                    LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                )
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
            // Best-effort read of HTTP error payload.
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

    // MARK: - Rich AWS Bedrock Error Diagnostics

    private static func statusCodeForBedrockException(_ exceptionType: String) -> Int {
        let lower = cleanErrorType(exceptionType).lowercased()
        switch lower {
        case "validationexception":
            return 400
        case "accessdeniedexception", "unauthorizedexception":
            return 403
        case "resourcenotfoundexception":
            return 404
        case "modeltimeoutexception":
            return 504
        case "throttlingexception", "servicequotaexceededexception":
            return 429
        case "modelerrorexception":
            return 424
        case "modelstreamerrorexception":
            return 502
        case "serviceunavailableexception", "modelnotreadyexception":
            return 503
        case "internalserverexception":
            return 500
        default:
            return 500
        }
    }

    private static func cleanErrorType(_ raw: String?) -> String {
        guard let raw else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let colonIndex = trimmed.firstIndex(of: ":") {
            return String(trimmed[..<colonIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private static func recommendedGeoPrefix(for region: String) -> String {
        let lower = region.lowercased()
        if lower.hasPrefix("eu-") { return "eu" }
        if lower.hasPrefix("ap-") { return "apac" }
        if lower.hasPrefix("us-") || lower.hasPrefix("ca-") || lower.hasPrefix("sa-") { return "us" }
        return "global"
    }

    private static func detectGeoPrefixMismatch(modelID: String, region: String) -> String? {
        let lowerModel = modelID.lowercased()
        let lowerRegion = region.lowercased()
        let expected = recommendedGeoPrefix(for: lowerRegion)

        if lowerModel.hasPrefix("us.") && !lowerRegion.hasPrefix("us-") {
            return "Model '\(modelID)' uses the 'us.' geo-prefix, which requires a US AWS region (current region: '\(region)'). Try the '\(expected).' or 'global.' prefix, or switch AWS Region to a US region such as us-east-1."
        }
        if lowerModel.hasPrefix("eu.") && !lowerRegion.hasPrefix("eu-") {
            return "Model '\(modelID)' uses the 'eu.' geo-prefix, which requires an EU AWS region (current region: '\(region)'). Try the '\(expected).' or 'global.' prefix, or switch AWS Region to an EU region such as eu-central-1."
        }
        if (lowerModel.hasPrefix("apac.") || lowerModel.hasPrefix("ap.")) && !lowerRegion.hasPrefix("ap-") {
            return "Model '\(modelID)' uses an Asia-Pacific geo-prefix, which requires an AP AWS region (current region: '\(region)'). Try the '\(expected).' or 'global.' prefix, or switch AWS Region."
        }
        return nil
    }

    static func classifyBedrockError(
        statusCode: Int,
        errorTypeHeader: String?,
        rawBody: String,
        region: String,
        modelID: String,
        authMode: LCAgentAuthMode
    ) -> LCAgentError {
        let errorType = cleanErrorType(errorTypeHeader)
        let extractedMessage = extractBedrockJSONMessage(from: rawBody)
            ?? rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        let scrubbed = LCAgentKeychain.scrubSecrets(from: extractedMessage)
        let truncated = scrubbed.count > 1_000 ? String(scrubbed.prefix(1_000)) + "…" : scrubbed

        let combinedLower = "\(errorType) \(truncated)".lowercased()
        let prefix = errorType.isEmpty ? "" : "[\(errorType)] "

        // 1. Context window overflow
        let contextKeywords = [
            "input is too long",
            "prompt is too long",
            "too many tokens",
            "maximum context",
            "context window",
            "exceeds the maximum number of tokens",
            "input length and max_tokens exceed",
            "token count exceeds"
        ]
        if [400, 413, 422].contains(statusCode) && contextKeywords.contains(where: { combinedLower.contains($0) }) {
            return .contextWindowExceeded
        }

        // 2. SigV4 SignatureDoesNotMatch / InvalidSignatureException
        if combinedLower.contains("signaturedoesnotmatch")
            || combinedLower.contains("invalidsignatureexception")
            || (combinedLower.contains("signature") && (combinedLower.contains("does not match") || combinedLower.contains("we calculated") || combinedLower.contains("not yet current") || combinedLower.contains("expired"))) {
            return .httpError(
                statusCode == 403 ? 403 : 401,
                "\(prefix)AWS SigV4 signature verification failed for region '\(region)'. Verify your AWS Secret Access Key, STS Session Token (if using temporary credentials), region, and device clock. Detail: \(truncated)"
            )
        }

        // 3. Expired / Invalid AWS credentials or bearer token
        if combinedLower.contains("expiredtokenexception")
            || combinedLower.contains("unrecognizedclientexception")
            || combinedLower.contains("invalidclienttokenid")
            || combinedLower.contains("security token included in the request is invalid")
            || combinedLower.contains("security token included in the request is expired") {
            let hint = authMode == .awsSigV4
                ? "Verify your AWS Access Key ID, Secret Access Key, and STS Session Token (temporary credentials may have expired)."
                : "Verify your Amazon Bedrock API Key or switch Authentication Mode to AWS SigV4."
            return .httpError(statusCode, "\(prefix)\(truncated) \(hint)")
        }

        // 4. SCP CallWithBearerToken restriction
        if combinedLower.contains("callwithbearertoken")
            || (authMode == .bearer && (statusCode == 401 || (statusCode == 403 && (combinedLower.contains("bearer") || combinedLower.contains("api key") || combinedLower.contains("scp"))))) {
            return .httpError(
                statusCode,
                "\(prefix)AWS Bedrock Bearer API Key request denied. An AWS Organization SCP or IAM policy may block `bedrock:CallWithBearerToken`, or the Bedrock API Key is invalid/expired. Allow `bedrock:CallWithBearerToken` or switch Authentication Mode to AWS SigV4 (IAM). Detail: \(truncated)"
            )
        }

        // 5. AWS Marketplace / Model Access not enabled
        if combinedLower.contains("use case details")
            || combinedLower.contains("aws-marketplace")
            || combinedLower.contains("marketplace")
            || combinedLower.contains("don't have access to the model")
            || combinedLower.contains("model access")
            || combinedLower.contains("enable access")
            || combinedLower.contains("not authorized to perform: aws-marketplace") {
            let modelLabel = modelID.isEmpty ? "this model" : "'\(modelID)'"
            return .httpError(
                statusCode,
                "\(prefix)Model access for \(modelLabel) is not enabled in AWS Bedrock (\(region)). Enable access in AWS Console → Amazon Bedrock → Model access (and ensure Anthropic use-case details / `aws-marketplace:Subscribe` permissions are configured). Detail: \(truncated)"
            )
        }

        // 6. On-demand vs Inference Profile or geo-prefix (us./eu./apac.) mismatch
        if combinedLower.contains("on-demand throughput isn’t supported")
            || combinedLower.contains("on-demand throughput isn't supported")
            || combinedLower.contains("retry your request with the id or arn of an inference profile") {
            let suggestedPrefix = recommendedGeoPrefix(for: region)
            let suggestion = modelID.isEmpty ? "" : " Try '\(suggestedPrefix).\(modelID)' or fetch Inference Profiles."
            return .httpError(
                statusCode,
                "\(prefix)AWS Bedrock requires a cross-region Inference Profile ID for '\(modelID)' in '\(region)'.\(suggestion) Detail: \(truncated)"
            )
        }

        if let geoMismatch = detectGeoPrefixMismatch(modelID: modelID, region: region),
           (statusCode == 400 || statusCode == 403 || statusCode == 404
            || combinedLower.contains("inference profile")
            || combinedLower.contains("not valid")
            || combinedLower.contains("region")
            || combinedLower.contains("identifier")) {
            return .httpError(statusCode, "\(prefix)\(geoMismatch) Detail: \(truncated)")
        }

        // 7. IAM AccessDeniedException
        if statusCode == 403 || combinedLower.contains("accessdeniedexception") || combinedLower.contains("access denied") {
            let base = truncated.isEmpty ? "Access denied by AWS Bedrock (\(region))." : truncated
            return .httpError(
                403,
                "\(prefix)\(base) Ensure IAM allows `bedrock:InvokeModelWithResponseStream`, `bedrock:InvokeModel`, `bedrock:ListInferenceProfiles`, and `bedrock:ListFoundationModels` in '\(region)'."
            )
        }

        // 8. ResourceNotFound / invalid model identifier
        if statusCode == 404 || combinedLower.contains("resourcenotfoundexception") {
            let base = truncated.isEmpty ? "Model '\(modelID)' was not found in AWS Bedrock region '\(region)'." : truncated
            return .httpError(404, "\(prefix)\(base)")
        }

        // 9. Throttling
        if statusCode == 429 || combinedLower.contains("throttlingexception") {
            let base = truncated.isEmpty ? "AWS Bedrock throttled requests in '\(region)'." : truncated
            return .httpError(429, "\(prefix)\(base)")
        }

        // 10. Generic Bedrock error
        let message = truncated.isEmpty
            ? "AWS Bedrock request failed in '\(region)' (HTTP \(statusCode))."
            : "\(prefix)\(truncated)"
        return .httpError(statusCode, message)
    }

    private static func extractBedrockJSONMessage(from rawBody: String) -> String? {
        guard let data = rawBody.data(using: .utf8),
              let json = parseJSONObject(data) else {
            return nil
        }
        if let message = json["message"] as? String, !message.isEmpty {
            return message
        }
        if let message = json["Message"] as? String, !message.isEmpty {
            return message
        }
        if let errDict = json["error"] as? [String: Any],
           let message = errDict["message"] as? String, !message.isEmpty {
            return message
        }
        if let errString = json["error"] as? String, !errString.isEmpty {
            return errString
        }
        return nil
    }

    // MARK: - JSON & Numeric Helpers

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

    private static func parseJSONObject(_ data: Data) -> [String: Any]? {
        guard !data.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func parseJSONObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return parseJSONObject(data)
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let intVal = raw as? Int { return intVal }
        if let doubleVal = raw as? Double,
           doubleVal.isFinite,
           doubleVal >= -9223372036854775808.0,
           doubleVal < 9223372036854775808.0 {
            return Int(doubleVal)
        }
        if let num = raw as? NSNumber { return num.intValue }
        if let str = raw as? String { return Int(str.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }
}
