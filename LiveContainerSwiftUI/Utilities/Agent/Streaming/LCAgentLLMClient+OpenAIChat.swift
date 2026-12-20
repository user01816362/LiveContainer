//
//  LCAgentLLMClient+OpenAIChat.swift
//  LiveContainerSwiftUI
//
//  OpenAI Chat Completions streaming adapter, usage accounting, and SSE error inference.
//

import Foundation

extension LCAgentLLMClient {
    static func streamOpenAIChat(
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

    static func inferOpenAISSEErrorCode(errorDict: [String: Any]) -> Int {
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
}
