//
//  LCAgentLLMClient+OpenAIChatMessages.swift
//  LiveContainerSwiftUI
//
//  OpenAI Chat Completions model capability helpers, image decoding, and message payload builder.
//

import Foundation

extension LCAgentLLMClient {
    // MARK: - 2. OpenAI Chat Completions (OpenAI, Azure, OpenRouter, DeepSeek, xAI, Groq, Mistral, Custom)

    static func bareModelName(_ modelID: String) -> String {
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

    static func supportsOpenAIReasoningEffort(_ modelID: String, provider: LCAgentProviderKind) -> Bool {
        guard provider == .openAI || provider == .azureOpenAI else { return false }
        let bare = bareModelName(modelID)
        if bare == "o1-mini" || bare == "o1-preview" || bare.hasPrefix("gpt-5-chat") {
            return false
        }
        return isOpenAINativeReasoningModel(modelID)
    }

    static func isReasoningCapableOpenAIModel(_ modelID: String) -> Bool {
        let bare = bareModelName(modelID)
        if bare == "o1-mini" || bare == "o1-preview" || bare.hasPrefix("gpt-5-chat") {
            return false
        }
        return isOpenAINativeReasoningModel(modelID)
    }

    static func isOpenRouterReasoningCandidate(_ modelID: String) -> Bool {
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

    static func supportsXAIOrGroqReasoningEffort(_ modelID: String, provider: LCAgentProviderKind) -> Bool {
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

    static func parseBase64DataURL(_ raw: String) -> (dataBase64: String, mimeType: String)? {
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

    static func extractBase64Image(from rawItem: Any) -> (dataBase64: String, mimeType: String, caption: String?)? {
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

    static func isLegacyAzureDeploymentURL(_ url: URL) -> Bool {
        url.path.lowercased().contains("/openai/deployments/")
    }

    static func buildOpenAIMessages(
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
}
