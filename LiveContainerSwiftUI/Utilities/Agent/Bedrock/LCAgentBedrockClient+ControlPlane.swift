//
//  LCAgentBedrockClient+ControlPlane.swift
//  LiveContainerSwiftUI
//
//  AWS Bedrock control-plane model discovery (inference profiles and foundation models).
//

import Foundation

extension LCAgentBedrockClient {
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
}
