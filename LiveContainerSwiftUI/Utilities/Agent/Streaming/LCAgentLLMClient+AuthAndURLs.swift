//
//  LCAgentLLMClient+AuthAndURLs.swift
//  LiveContainerSwiftUI
//
//  Provider credential/header resolution and idempotent URLComponents endpoint normalizers.
//

import Foundation

extension LCAgentLLMClient {
    // MARK: - Unified Official-Standard Credential & Header Helpers

    typealias ResolvedCredential = (mode: LCAgentAuthMode, headerName: String, secret: String?)

    private static func resolveOverrideOrKeychainSecret(
        overrideSecret: String?,
        keychainLoader: () -> String?
    ) -> String? {
        if let overrideSecret {
            let cleaned = LCAgentKeychain.sanitizeSecret(overrideSecret)
            return cleaned.isEmpty ? nil : cleaned
        }
        guard let stored = keychainLoader() else { return nil }
        let cleaned = LCAgentKeychain.sanitizeSecret(stored)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func resolveCredential(
        config: LCAgentProviderConfig,
        credentialOverride: LCAgentCredentialOverride?
    ) async throws -> ResolvedCredential {
        switch config.activeProvider {
        case .anthropic:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
            ) else {
                throw LCAgentError.missingAPIKey(.anthropic)
            }
            return (mode: .xAPIKey, headerName: "x-api-key", secret: secret)

        case .openAI:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
            ) else {
                throw LCAgentError.missingAPIKey(.openAI)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .deepSeek:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
            ) else {
                throw LCAgentError.missingAPIKey(.deepSeek)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .openRouter:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
            ) else {
                throw LCAgentError.missingAPIKey(.openRouter)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .xAI:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
            ) else {
                throw LCAgentError.missingAPIKey(.xAI)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .groq:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
            ) else {
                throw LCAgentError.missingAPIKey(.groq)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .mistral:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
            ) else {
                throw LCAgentError.missingAPIKey(.mistral)
            }
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .gemini:
            guard let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
            ) else {
                throw LCAgentError.missingAPIKey(.gemini)
            }
            return (mode: .customHeader, headerName: "x-goog-api-key", secret: secret)

        case .azureOpenAI:
            let mode = credentialOverride?.authMode ?? config.azureAuthMode
            switch mode {
            case .none:
                return (mode: .none, headerName: "", secret: nil)
            case .bearer, .oauthPKCE:
                guard let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
                ) else {
                    throw LCAgentError.missingAPIKey(.azureOpenAI)
                }
                return (mode: .bearer, headerName: "Authorization", secret: secret)
            case .customHeader, .xAPIKey, .awsSigV4:
                guard let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
                ) else {
                    throw LCAgentError.missingAPIKey(.azureOpenAI)
                }
                let headerName = LCAgentKeychain.sanitizeHeaderName(
                    credentialOverride?.customHeaderName ?? "api-key",
                    fallback: "api-key"
                )
                return (mode: .customHeader, headerName: headerName, secret: secret)
            }

        case .awsBedrock:
            let mode = credentialOverride?.authMode ?? config.awsAuthMode
            if mode == .awsSigV4 {
                return (mode: .awsSigV4, headerName: "Authorization", secret: nil)
            }
            let secret = resolveOverrideOrKeychainSecret(
                overrideSecret: credentialOverride?.secret,
                keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
            )
            return (mode: .bearer, headerName: "Authorization", secret: secret)

        case .appleFoundationModels:
            return (mode: .none, headerName: "", secret: nil)

        case .custom:
            let mode = credentialOverride?.authMode ?? config.customAuthMode
            switch mode {
            case .none:
                return (mode: .none, headerName: "", secret: nil)

            case .oauthPKCE:
                let token: String?
                if let overrideSecret = credentialOverride?.secret {
                    let cleaned = LCAgentKeychain.sanitizeSecret(overrideSecret)
                    if !cleaned.isEmpty {
                        token = cleaned
                    } else {
                        token = await LCAgentOAuthAuthenticator.refreshAccessTokenIfNeeded(
                            config: config.oauthConfig,
                            account: config.keychainOAuthAccount
                        )
                    }
                } else {
                    token = await LCAgentOAuthAuthenticator.refreshAccessTokenIfNeeded(
                        config: config.oauthConfig,
                        account: config.keychainOAuthAccount
                    )
                }
                guard let token, !token.isEmpty else {
                    throw LCAgentError.oauthError(
                        "Not signed in with OAuth. Sign in or switch Authentication Mode to None."
                    )
                }
                return (mode: .oauthPKCE, headerName: "Authorization", secret: token)

            case .bearer:
                let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
                )
                return (mode: .bearer, headerName: "Authorization", secret: secret)

            case .xAPIKey:
                let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
                )
                return (mode: .xAPIKey, headerName: "x-api-key", secret: secret)

            case .customHeader:
                let headerName = LCAgentKeychain.sanitizeHeaderName(
                    credentialOverride?.customHeaderName ?? config.customAuthHeaderName,
                    fallback: "X-API-Key"
                )
                let secret = resolveOverrideOrKeychainSecret(
                    overrideSecret: credentialOverride?.secret,
                    keychainLoader: { LCAgentKeychain.loadAPIKey(for: config) }
                )
                return (mode: .customHeader, headerName: headerName, secret: secret)

            case .awsSigV4:
                return (mode: .awsSigV4, headerName: "Authorization", secret: nil)
            }
        }
    }

    private static func mergeAnthropicBetaHeader(_ existing: String?, adding additions: [String]) -> String {
        var ordered: [String] = []
        var seenLower: Set<String> = []

        func ingest(_ raw: String) {
            for token in raw.split(separator: ",") {
                let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                if seenLower.insert(cleaned.lowercased()).inserted {
                    ordered.append(cleaned)
                }
            }
        }

        if let existing {
            ingest(existing)
        }
        for item in additions {
            ingest(item)
        }
        return ordered.joined(separator: ",")
    }

    static func applyRequestHeaders(
        to request: inout URLRequest,
        config: LCAgentProviderConfig,
        credential: ResolvedCredential,
        isStreaming: Bool,
        anthropicBetas: [String] = []
    ) {
        request.setValue(
            isStreaming ? "text/event-stream, application/json" : "application/json",
            forHTTPHeaderField: "Accept"
        )

        if config.activeWireFormat == .claudeMessages {
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            if !anthropicBetas.isEmpty {
                let merged = mergeAnthropicBetaHeader(
                    request.value(forHTTPHeaderField: "anthropic-beta"),
                    adding: anthropicBetas
                )
                if !merged.isEmpty {
                    request.setValue(merged, forHTTPHeaderField: "anthropic-beta")
                }
            }
        }

        if config.activeProvider == .openRouter {
            request.setValue("https://github.com/user01816362/LiveContainer", forHTTPHeaderField: "HTTP-Referer")
            request.setValue("LiveContainer Studio", forHTTPHeaderField: "X-Title")
        }

        if config.activeProvider == .openAI {
            let org = config.openAIOrganization.trimmingCharacters(in: .whitespacesAndNewlines)
            if !org.isEmpty {
                request.setValue(org, forHTTPHeaderField: "OpenAI-Organization")
            }
            let project = config.openAIProject.trimmingCharacters(in: .whitespacesAndNewlines)
            if !project.isEmpty {
                request.setValue(project, forHTTPHeaderField: "OpenAI-Project")
            }
        }

        if let secret = credential.secret, !secret.isEmpty {
            switch credential.mode {
            case .none, .awsSigV4:
                break
            case .bearer, .oauthPKCE:
                request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
            case .xAPIKey:
                request.setValue(secret, forHTTPHeaderField: "x-api-key")
            case .customHeader:
                let headerName = LCAgentKeychain.sanitizeHeaderName(credential.headerName, fallback: "X-API-Key")
                request.setValue(secret, forHTTPHeaderField: headerName)
            }
        }

        // Apply user-configured extra headers cleanly:
        // - Merge `anthropic-beta` comma-separated (deduplicated) rather than overwriting.
        // - Preserve existing `Content-Type` unless the user explicitly specified one.
        let extraHeaders = config.sanitizedExtraHeaders()
        for (rawName, rawValue) in extraHeaders {
            let trimmedValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedValue.isEmpty else { continue }
            let lowerName = rawName.lowercased()
            if lowerName == "anthropic-beta" {
                let merged = mergeAnthropicBetaHeader(
                    request.value(forHTTPHeaderField: "anthropic-beta"),
                    adding: [trimmedValue]
                )
                if !merged.isEmpty {
                    request.setValue(merged, forHTTPHeaderField: "anthropic-beta")
                }
            } else if lowerName == "content-type" {
                request.setValue(trimmedValue, forHTTPHeaderField: "Content-Type")
            } else {
                request.setValue(trimmedValue, forHTTPHeaderField: rawName)
            }
        }
    }

    // MARK: - URLComponents-Based Idempotent URL Normalizers

    private static func normalizedBaseComponents(
        from baseURL: URL,
        stripSuffixes: [String]
    ) -> URLComponents {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        var path = components.path
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }

        let orderedSuffixes = stripSuffixes.sorted { $0.count > $1.count }
        var stripped = true
        while stripped {
            stripped = false
            let lower = path.lowercased()
            for suffix in orderedSuffixes {
                if lower.hasSuffix(suffix) {
                    path = String(path.dropLast(suffix.count))
                    while path.hasSuffix("/") {
                        path.removeLast()
                    }
                    stripped = true
                    break
                }
            }
        }

        // Deduplicate accidental /v1/v1 segments (case-insensitive).
        while let range = path.range(of: "/v1/v1", options: .caseInsensitive) {
            path.replaceSubrange(range, with: "/v1")
        }

        components.path = path
        return components
    }

    private static func pathEndsWithVersionSegment(_ path: String) -> Bool {
        let segments = path.split(separator: "/")
        guard let last = segments.last?.lowercased() else { return false }
        guard last.hasPrefix("v"), last.count >= 2 else { return false }
        return last.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func pathEndsWithGeminiVersionSegment(_ path: String) -> Bool {
        let segments = path.split(separator: "/")
        guard let last = segments.last?.lowercased() else { return false }
        if last == "v1" || last == "v1beta" || last == "v1alpha" {
            return true
        }
        guard last.hasPrefix("v"), last.count >= 2 else { return false }
        let rest = last.dropFirst()
        let digits = rest.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty else { return false }
        let tail = rest.dropFirst(digits.count)
        return tail.isEmpty || tail == "beta" || tail == "alpha"
    }

    private static func mergeQueryItems(
        _ existing: [URLQueryItem]?,
        setting updates: [(name: String, value: String?)]
    ) -> [URLQueryItem]? {
        var items = existing ?? []
        for (name, value) in updates {
            items.removeAll { $0.name == name }
            if let value {
                items.append(URLQueryItem(name: name, value: value))
            }
        }
        return items.isEmpty ? nil : items
    }

    static func resolveOpenAIBaseURL(baseURL: URL, provider: LCAgentProviderKind = .openAI) -> URL {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/chat/completions", "/responses", "/models", "/api/tags", "/api/chat"]
        )
        let lowerPath = components.path.lowercased()
        let hasAPIVersion = components.queryItems?.contains(where: { $0.name.lowercased() == "api-version" }) == true
        if provider == .azureOpenAI {
            if lowerPath.isEmpty {
                components.path = "/openai/v1"
            } else if lowerPath == "/openai" && !hasAPIVersion {
                components.path = "/openai/v1"
            }
            // Legacy /openai/deployments/<name> and /openai/v1 paths (plus ?api-version=...) stay intact.
        } else if components.path.isEmpty {
            components.path = "/v1"
        }
        return components.url ?? baseURL
    }

    static func resolveOpenAIChatURL(baseURL: URL, provider: LCAgentProviderKind = .openAI) -> URL {
        let normalized = resolveOpenAIBaseURL(baseURL: baseURL, provider: provider)
        guard var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else {
            return normalized
        }
        components.path += "/chat/completions"
        return components.url ?? normalized
    }

    static func resolveOpenAIResponsesURL(from baseURL: URL, provider: LCAgentProviderKind = .openAI) -> URL {
        let normalized = resolveOpenAIBaseURL(baseURL: baseURL, provider: provider)
        guard var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else {
            return normalized
        }
        components.path += "/responses"
        return components.url ?? normalized
    }

    static func resolveOpenAIModelsURL(baseURL: URL, provider: LCAgentProviderKind = .openAI) -> URL {
        let normalized = resolveOpenAIBaseURL(baseURL: baseURL, provider: provider)
        guard var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else {
            return normalized
        }
        components.path += "/models"
        return components.url ?? normalized
    }

    static func resolveOpenRouterKeyURL(baseURL: URL) -> URL {
        let normalized = resolveOpenAIBaseURL(baseURL: baseURL, provider: .openRouter)
        guard var components = URLComponents(url: normalized, resolvingAgainstBaseURL: false) else {
            return normalized
        }
        components.path += "/key"
        return components.url ?? normalized
    }

    static func resolveOllamaTagsURL(baseURL: URL) -> URL {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/chat/completions", "/responses", "/models", "/api/tags", "/api/show", "/api/chat", "/api/v0/models", "/v1"]
        )
        components.path += "/api/tags"
        return components.url ?? baseURL
    }

    static func resolveOllamaShowURL(baseURL: URL) -> URL {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/chat/completions", "/responses", "/models", "/api/tags", "/api/show", "/api/chat", "/api/v0/models", "/v1"]
        )
        components.path += "/api/show"
        return components.url ?? baseURL
    }

    static func resolveLMStudioModelsURL(baseURL: URL) -> URL {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/chat/completions", "/responses", "/models", "/api/tags", "/api/show", "/api/chat", "/api/v0/models", "/v1"]
        )
        components.path += "/api/v0/models"
        return components.url ?? baseURL
    }

    private static func resolveAnthropicBaseComponents(baseURL: URL) -> URLComponents {
        var components = normalizedBaseComponents(
            from: baseURL,
            stripSuffixes: ["/messages", "/models"]
        )
        if !pathEndsWithVersionSegment(components.path) {
            components.path += "/v1"
        }
        return components
    }

    static func resolveAnthropicMessagesURL(baseURL: URL) -> URL {
        var components = resolveAnthropicBaseComponents(baseURL: baseURL)
        components.path += "/messages"
        return components.url ?? baseURL
    }

    static func resolveAnthropicModelsURL(
        baseURL: URL,
        limit: Int? = nil,
        afterID: String? = nil
    ) -> URL {
        var components = resolveAnthropicBaseComponents(baseURL: baseURL)
        components.path += "/models"
        var queryUpdates: [(String, String?)] = []
        if let limit {
            queryUpdates.append(("limit", String(limit)))
        }
        if let afterID, !afterID.isEmpty {
            queryUpdates.append(("after_id", afterID))
        } else if limit != nil {
            queryUpdates.append(("after_id", nil))
        }
        if !queryUpdates.isEmpty {
            components.queryItems = mergeQueryItems(components.queryItems, setting: queryUpdates)
        }
        return components.url ?? baseURL
    }

    private static func resolveGeminiBaseComponents(baseURL: URL) -> URLComponents {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) ?? URLComponents()
        var path = components.path
        while path.contains("//") {
            path = path.replacingOccurrences(of: "//", with: "/")
        }
        while path.hasSuffix("/") {
            path.removeLast()
        }

        if let modelsSlashRange = path.range(of: "/models/", options: .caseInsensitive) {
            path = String(path[..<modelsSlashRange.lowerBound])
        } else if path.lowercased().hasSuffix("/models") {
            path = String(path.dropLast("/models".count))
        }

        while path.hasSuffix("/") {
            path.removeLast()
        }

        // Preserve Vertex AI URLs (/v1/publishers/google/... or aiplatform.googleapis.com) without forcing /v1beta.
        let hostLower = components.host?.lowercased() ?? ""
        let pathLower = path.lowercased()
        let isVertexAI = hostLower.contains("aiplatform.googleapis.com") || pathLower.contains("/publishers/google")
        if isVertexAI {
            if !pathLower.contains("/publishers/google") {
                if path.isEmpty {
                    path = "/v1/publishers/google"
                } else {
                    path += "/publishers/google"
                }
            }
        } else if !pathEndsWithGeminiVersionSegment(path) {
            path += "/v1beta"
        }

        components.path = path
        return components
    }

    private static func encodedGeminiModelSegment(_ modelID: String) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = trimmed.hasPrefix("models/") ? String(trimmed.dropFirst("models/".count)) : trimmed
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/:?#[]@"))
        return bare.addingPercentEncoding(withAllowedCharacters: allowed) ?? bare
    }

    static func resolveGeminiStreamURL(baseURL: URL, modelID: String) throws -> URL {
        var components = resolveGeminiBaseComponents(baseURL: baseURL)
        let encodedModel = encodedGeminiModelSegment(modelID)
        let basePercentPath = components.percentEncodedPath
        components.percentEncodedPath = "\(basePercentPath)/models/\(encodedModel):streamGenerateContent"
        components.queryItems = mergeQueryItems(components.queryItems, setting: [("alt", "sse")])
        guard let url = components.url else {
            throw LCAgentError.invalidEndpointURL("Could not build Gemini endpoint URL for model '\(modelID)'.")
        }
        return url
    }

    static func resolveGeminiGenerateURL(baseURL: URL, modelID: String) throws -> URL {
        var components = resolveGeminiBaseComponents(baseURL: baseURL)
        let encodedModel = encodedGeminiModelSegment(modelID)
        let basePercentPath = components.percentEncodedPath
        components.percentEncodedPath = "\(basePercentPath)/models/\(encodedModel):generateContent"
        components.queryItems = mergeQueryItems(components.queryItems, setting: [("alt", nil)])
        guard let url = components.url else {
            throw LCAgentError.invalidEndpointURL("Could not build Gemini endpoint URL for model '\(modelID)'.")
        }
        return url
    }

    static func resolveGeminiModelsURL(
        baseURL: URL,
        pageSize: Int = 1000,
        pageToken: String? = nil
    ) -> URL {
        var components = resolveGeminiBaseComponents(baseURL: baseURL)
        components.path += "/models"
        let tokenValue = (pageToken?.isEmpty == false) ? pageToken : nil
        components.queryItems = mergeQueryItems(
            components.queryItems,
            setting: [
                ("pageSize", String(pageSize)),
                ("pageToken", tokenValue),
                ("alt", nil)
            ]
        )
        return components.url ?? baseURL
    }
}
