//
//  LCAgentBedrockClient+ConverseRequest.swift
//  LiveContainerSwiftUI
//
//  AWS Bedrock Converse request body, inference/thinking fields, and message serialization.
//

import Foundation

extension LCAgentBedrockClient {
    // MARK: - Converse Request Construction

    static func buildConverseRequestBody(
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
}
