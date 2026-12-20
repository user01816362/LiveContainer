//
//  LCAgentLLMClient+OpenAIResponses.swift
//  LiveContainerSwiftUI
//
//  OpenAI Responses API (/v1/responses) streaming adapter and input item serialization.
//

import Foundation

extension LCAgentLLMClient {
    // MARK: - 2b. OpenAI Responses API (POST /v1/responses)

    static func streamOpenAIResponses(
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
}
