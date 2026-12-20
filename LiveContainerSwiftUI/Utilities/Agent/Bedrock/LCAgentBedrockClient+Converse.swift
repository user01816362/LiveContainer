//
//  LCAgentBedrockClient+Converse.swift
//  LiveContainerSwiftUI
//
//  Core AWS Bedrock client type, ConverseStream streaming adapter, and Converse probe.
//

import Foundation

// MARK: - Native AWS Bedrock Client

enum LCAgentBedrockClient {
    enum ResolvedAuth: Sendable {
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
}
