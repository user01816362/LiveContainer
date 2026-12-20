//
//  LCAgentLLMClient+Discovery.swift
//  LiveContainerSwiftUI
//
//  Provider model catalog discovery, local server metadata enrichment, and endpoint probing.
//

import Foundation

extension LCAgentLLMClient {
    // MARK: - Model Discovery & Connection Test

    static func fetchModelsStrict(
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

    static func deduplicateModels(_ models: [LCAgentModelOption]) -> [LCAgentModelOption] {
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

    /// Lightweight non-streaming probe used when `/models` returns 403/404/405/501
    /// (common on scoped API keys, legacy Azure deployments, proxies, and WAF-fronted gateways).
    static func probeEndpointWithNonStreamingRequest(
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
}
