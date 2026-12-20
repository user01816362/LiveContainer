//
//  LCAgentLLMClient+Gemini.swift
//  LiveContainerSwiftUI
//
//  Native Google Gemini and Vertex AI streaming adapter, thinking config, and schema sanitization.
//

import Foundation

extension LCAgentLLMClient {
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

    static func streamGeminiNative(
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
}
