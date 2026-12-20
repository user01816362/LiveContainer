//
//  LCAgentLLMClient+Anthropic.swift
//  LiveContainerSwiftUI
//
//  Anthropic Claude Messages streaming adapter, thinking configuration, and prompt caching.
//

import Foundation

extension LCAgentLLMClient {
    // MARK: - 1. Anthropic Claude Messages

    private struct ClaudeThinkingConfiguration {
        let thinkingPayload: [String: Any]
        let outputConfig: [String: Any]?
        let maxTokens: Int
        let betaHeaders: [String]
    }

    static func streamClaudeMessages(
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

    static func splitSystemPrompt(_ systemPrompt: String) -> (stablePrefix: String, dynamicSuffix: String?, joinedPlain: String) {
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
}
