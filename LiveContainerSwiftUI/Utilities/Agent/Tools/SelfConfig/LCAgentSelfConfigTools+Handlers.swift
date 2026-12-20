//
//  LCAgentSelfConfigTools+Handlers.swift
//  LiveContainerSwiftUI
//
//  Model catalog, connectivity probe, Keychain credential, and Web Search
//  action handlers for LCAgentSelfConfigTools.
//

import Foundation

extension LCAgentSelfConfigTools {

    // MARK: - Model Catalog & Connectivity Handlers

    static func handleListModels(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        await LCAgentSessionManager.shared.waitUntilLoaded()

        let requestedRaw = trimmedArg(args, "provider")
        let snapshot = await MainActor.run { () -> (
            config: LCAgentProviderConfig,
            available: [LCAgentModelOption],
            isFallback: Bool,
            lastFetched: Date?,
            fetchError: String?
        ) in
            let manager = LCAgentSessionManager.shared
            return (
                manager.config,
                manager.availableModels,
                manager.isUsingFallbackModels,
                manager.lastModelsFetchedAt,
                manager.modelFetchError
            )
        }

        let targetProvider: LCAgentProviderKind
        if requestedRaw.isEmpty {
            targetProvider = snapshot.config.activeProvider
        } else if let parsed = parseProviderKind(requestedRaw) {
            targetProvider = parsed
        } else {
            let valid = LCAgentProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
            return errorOutcome("Unknown provider '\(requestedRaw)'. Allowed: \(valid).")
        }

        let models: [LCAgentModelOption]
        let isFallback: Bool
        let lastFetched: Date?
        let fetchError: String?

        if targetProvider == snapshot.config.activeProvider {
            models = snapshot.available.isEmpty ? targetProvider.fallbackModels : snapshot.available
            isFallback = snapshot.available.isEmpty ? true : snapshot.isFallback
            lastFetched = snapshot.lastFetched
            fetchError = snapshot.fetchError
        } else {
            models = targetProvider.fallbackModels
            isFallback = true
            lastFetched = nil
            fetchError = nil
        }

        let selectedModelID = snapshot.config.selectedModelByProvider[targetProvider.rawValue]
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? targetProvider.defaultModelID

        return formatModelsOutcome(
            provider: targetProvider,
            selectedModelID: selectedModelID,
            models: models,
            isFallback: isFallback,
            lastFetched: lastFetched,
            fetchError: fetchError,
            headerPrefix: "Models for \(targetProvider.displayName) (\(targetProvider.rawValue)):"
        )
    }

    static func handleRefreshModels(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        await LCAgentSessionManager.shared.waitUntilLoaded()

        let requestedRaw = trimmedArg(args, "provider")
        let currentConfig = await MainActor.run { LCAgentSessionManager.shared.config }

        let targetProvider: LCAgentProviderKind
        if requestedRaw.isEmpty {
            targetProvider = currentConfig.activeProvider
        } else if let parsed = parseProviderKind(requestedRaw) {
            targetProvider = parsed
        } else {
            let valid = LCAgentProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
            return errorOutcome("Unknown provider '\(requestedRaw)'. Allowed: \(valid).")
        }

        if targetProvider == currentConfig.activeProvider {
            await LCAgentSessionManager.shared.refreshModels(force: true)
            let updatedSnapshot = await MainActor.run { () -> (
                models: [LCAgentModelOption],
                isFallback: Bool,
                lastFetched: Date?,
                fetchError: String?,
                selectedModelID: String
            ) in
                let manager = LCAgentSessionManager.shared
                return (
                    manager.availableModels.isEmpty ? targetProvider.fallbackModels : manager.availableModels,
                    manager.isUsingFallbackModels,
                    manager.lastModelsFetchedAt,
                    manager.modelFetchError,
                    manager.config.selectedModelID
                )
            }
            return formatModelsOutcome(
                provider: targetProvider,
                selectedModelID: updatedSnapshot.selectedModelID,
                models: updatedSnapshot.models,
                isFallback: updatedSnapshot.isFallback,
                lastFetched: updatedSnapshot.lastFetched,
                fetchError: updatedSnapshot.fetchError,
                headerPrefix: "Refreshed model catalog for \(targetProvider.displayName) (\(targetProvider.rawValue)):"
            )
        } else {
            var targetConfig = currentConfig
            targetConfig.activeProvider = targetProvider
            do {
                let result = try await LCAgentLLMClient.fetchModelCatalog(config: targetConfig)
                if !result.isFallback && !result.models.isEmpty {
                    await MainActor.run {
                        LCAgentSessionManager.shared.applyFetchedModels(result.models, for: targetConfig)
                    }
                }
                return formatModelsOutcome(
                    provider: targetProvider,
                    selectedModelID: targetConfig.selectedModelID,
                    models: result.models.isEmpty ? targetProvider.fallbackModels : result.models,
                    isFallback: result.isFallback,
                    lastFetched: result.isFallback ? nil : result.fetchedAt,
                    fetchError: result.fetchError,
                    headerPrefix: "Refreshed model catalog for \(targetProvider.displayName) (\(targetProvider.rawValue)):"
                )
            } catch {
                let scrubbed = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                return errorOutcome("Failed to refresh models for \(targetProvider.displayName): \(scrubbed)")
            }
        }
    }

    static func handleTestConnection(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        await LCAgentSessionManager.shared.waitUntilLoaded()
        var targetConfig = await MainActor.run { LCAgentSessionManager.shared.config }

        let requestedProvider = trimmedArg(args, "provider")
        if !requestedProvider.isEmpty {
            guard let parsed = parseProviderKind(requestedProvider) else {
                let valid = LCAgentProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
                return errorOutcome("Unknown provider '\(requestedProvider)'. Allowed: \(valid).")
            }
            targetConfig.activeProvider = parsed
        }
        let requestedModel = trimmedArg(args, "model_id")
        if !requestedModel.isEmpty {
            targetConfig.selectedModelID = requestedModel
        }

        do {
            let result = try await LCAgentLLMClient.testConnection(config: targetConfig)
            if !result.fetchedModels.isEmpty {
                let finalTarget = targetConfig
                await MainActor.run {
                    LCAgentSessionManager.shared.applyFetchedModels(result.fetchedModels, for: finalTarget)
                }
            }
            let payload: [String: Any] = [
                "ok": true,
                "provider": targetConfig.activeProvider.rawValue,
                "provider_display_name": targetConfig.activeProvider.displayName,
                "model_id": targetConfig.selectedModelID,
                "wire_format": targetConfig.activeWireFormat.rawValue,
                "latency_ms": result.latencyMs,
                "probe_used_fallback": result.probeUsedFallback,
                "fetched_models_count": result.fetchedModels.count,
                "message": LCAgentKeychain.scrubSecrets(from: result.message)
            ]
            return jsonOutcome(payload)
        } catch {
            let scrubbed = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
            let kind = LCAgentError.classifyErrorKind(from: error).rawValue
            return errorOutcome(
                "Connection test failed for \(targetConfig.activeProvider.displayName) (\(targetConfig.activeProvider.rawValue), error_kind=\(kind)): \(scrubbed)"
            )
        }
    }

    // MARK: - Credential Handlers

    static func handleSetCredential(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let wsProviderRaw = trimmedArg(args, "web_search_provider")
        let awsAccessRaw = args["aws_access_key_id"]?.stringValue ?? ""
        let awsSecretRaw = args["aws_secret_access_key"]?.stringValue ?? ""
        let awsSessionRaw = args["aws_session_token"]?.stringValue
        let providerRaw = trimmedArg(args, "provider")
        let apiKeyRaw = args["api_key"]?.stringValue ?? ""

        // 1. Web search API key
        if !wsProviderRaw.isEmpty {
            guard let wsProvider = parseWebSearchProvider(wsProviderRaw) else {
                let valid = LCWebSearchProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
                return errorOutcome("Unknown web_search_provider '\(wsProviderRaw)'. Allowed: \(valid).")
            }
            let cleaned = LCAgentKeychain.sanitizeSecret(apiKeyRaw)
            guard !cleaned.isEmpty else {
                return errorOutcome("set_credential requires a non-empty 'api_key' for web_search_provider '\(wsProvider.rawValue)'. Use delete_credential(confirm: true) to remove an existing key.")
            }
            do {
                try LCAgentKeychain.saveWebSearchAPIKey(cleaned, for: wsProvider)
                let preview = LCAgentKeychain.maskedWebSearchAPIKeyPreview(for: wsProvider) ?? "••••"
                return LCAgentToolExecutionOutcome(
                    content: "Saved web search API key for \(wsProvider.displayName) (\(wsProvider.rawValue)) in Keychain (preview: \(preview))."
                )
            } catch {
                return errorOutcome("Failed to save web search API key: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
            }
        }

        // 2. AWS SigV4 credentials
        if !awsAccessRaw.isEmpty || !awsSecretRaw.isEmpty {
            let cleanedAccess = LCAgentKeychain.sanitizeSecret(awsAccessRaw)
            let cleanedSecret = LCAgentKeychain.sanitizeSecret(awsSecretRaw)
            guard !cleanedAccess.isEmpty, !cleanedSecret.isEmpty else {
                return errorOutcome("Saving AWS credentials requires both non-empty 'aws_access_key_id' and 'aws_secret_access_key' (optional 'aws_session_token').")
            }
            do {
                try LCAgentKeychain.saveAWSCredentials(
                    accessKeyID: cleanedAccess,
                    secretAccessKey: cleanedSecret,
                    sessionToken: awsSessionRaw
                )
                await MainActor.run {
                    LCAgentSessionManager.shared.notifyCredentialsChanged()
                }
                let preview = LCAgentKeychain.maskedAWSAccessKeyPreview() ?? "••••"
                let hasSession = !LCAgentKeychain.sanitizeSecret(awsSessionRaw ?? "").isEmpty
                return LCAgentToolExecutionOutcome(
                    content: "Saved AWS SigV4 credentials in Keychain (access_key preview: \(preview), session_token_set: \(hasSession))."
                )
            } catch {
                return errorOutcome("Failed to save AWS credentials: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
            }
        }

        // 3. AI Provider API key
        guard !providerRaw.isEmpty else {
            return errorOutcome("set_credential requires either ('provider' + 'api_key'), ('aws_access_key_id' + 'aws_secret_access_key'), or ('web_search_provider' + 'api_key').")
        }
        guard let provider = parseProviderKind(providerRaw) else {
            let valid = LCAgentProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
            return errorOutcome("Unknown provider '\(providerRaw)'. Allowed: \(valid).")
        }
        guard provider != .appleFoundationModels else {
            return errorOutcome("Apple On-Device Foundation Models does not use an API key.")
        }
        let cleanedKey = LCAgentKeychain.sanitizeSecret(apiKeyRaw)
        guard !cleanedKey.isEmpty else {
            return errorOutcome("set_credential requires a non-empty 'api_key' for provider '\(provider.rawValue)'. Use delete_credential(confirm: true) to remove an existing key.")
        }

        do {
            try LCAgentKeychain.saveAPIKey(cleanedKey, for: provider)
            await MainActor.run {
                LCAgentSessionManager.shared.notifyCredentialsChanged()
            }
            let preview = LCAgentKeychain.maskedAPIKeyPreview(for: provider) ?? "••••"
            return LCAgentToolExecutionOutcome(
                content: "Saved API key for \(provider.displayName) (\(provider.rawValue)) in Keychain (preview: \(preview))."
            )
        } catch {
            return errorOutcome("Failed to save API key for \(provider.displayName): \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    static func handleDeleteCredential(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("delete_credential permanently removes stored Keychain secrets and requires confirm: true.")
        }

        let credType = trimmedArg(args, "credential_type").lowercased()
        let wsProviderRaw = trimmedArg(args, "web_search_provider")
        let providerRaw = trimmedArg(args, "provider")
        let oauthAccountRaw = trimmedArg(args, "oauth_account")
        let oauthAccount = oauthAccountRaw.isEmpty ? "custom" : oauthAccountRaw

        if credType == "web_search" || (!wsProviderRaw.isEmpty && credType.isEmpty) {
            guard !wsProviderRaw.isEmpty, let wsProvider = parseWebSearchProvider(wsProviderRaw) else {
                let valid = LCWebSearchProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
                return errorOutcome("delete_credential for web search requires a valid 'web_search_provider' (\(valid)).")
            }
            LCAgentKeychain.deleteWebSearchAPIKey(for: wsProvider)
            return LCAgentToolExecutionOutcome(
                content: "Deleted web search API key for \(wsProvider.displayName) (\(wsProvider.rawValue)) from Keychain."
            )
        }

        if credType == "aws" {
            LCAgentKeychain.deleteAWSCredentials()
            await MainActor.run {
                LCAgentSessionManager.shared.notifyCredentialsChanged()
            }
            return LCAgentToolExecutionOutcome(
                content: "Deleted AWS SigV4 credentials (access key, secret key, session token) from Keychain."
            )
        }

        if credType == "oauth" {
            LCAgentKeychain.deleteOAuthTokens(account: oauthAccount)
            await MainActor.run {
                LCAgentSessionManager.shared.notifyCredentialsChanged()
            }
            return LCAgentToolExecutionOutcome(
                content: "Deleted OAuth tokens (account='\(oauthAccount)') from Keychain."
            )
        }

        if credType == "api_key" || !providerRaw.isEmpty {
            guard !providerRaw.isEmpty, let provider = parseProviderKind(providerRaw) else {
                let valid = LCAgentProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
                return errorOutcome("delete_credential requires a valid 'provider' (\(valid)), or specify credential_type ('aws', 'oauth', 'web_search').")
            }
            LCAgentKeychain.deleteAPIKey(for: provider)
            await MainActor.run {
                LCAgentSessionManager.shared.notifyCredentialsChanged()
            }
            return LCAgentToolExecutionOutcome(
                content: "Deleted API key for \(provider.displayName) (\(provider.rawValue)) from Keychain."
            )
        }

        return errorOutcome(
            "Specify what to delete: 'provider' (for provider API key), 'web_search_provider' (for web search key), or credential_type='aws' / 'oauth'."
        )
    }

    // MARK: - Web Search Handlers

    static func handleGetWebSearch() async -> LCAgentToolExecutionOutcome {
        let wsConfig = await MainActor.run { LCMCPClientManager.shared.webSearchConfig }

        var providersList: [[String: Any]] = []
        for kind in LCWebSearchProviderKind.allCases {
            var item: [String: Any] = [
                "provider": kind.rawValue,
                "display_name": kind.displayName,
                "requires_api_key": kind.requiresAPIKey,
                "supports_optional_api_key": kind.supportsOptionalAPIKey,
                "requires_base_url": kind.requiresBaseURL,
                "has_api_key": LCAgentKeychain.hasWebSearchAPIKey(for: kind),
                "is_active": kind == wsConfig.provider
            ]
            if let preview = LCAgentKeychain.maskedWebSearchAPIKeyPreview(for: kind) {
                item["masked_api_key"] = preview
            }
            providersList.append(item)
        }

        var root: [String: Any] = [
            "provider": wsConfig.provider.rawValue,
            "provider_display_name": wsConfig.provider.displayName,
            "custom_base_url": wsConfig.customBaseURL,
            "default_max_results": wsConfig.defaultMaxResults,
            "has_api_key": LCAgentKeychain.hasWebSearchAPIKey(for: wsConfig.provider),
            "providers": providersList
        ]
        if let activePreview = LCAgentKeychain.maskedWebSearchAPIKeyPreview(for: wsConfig.provider) {
            root["masked_api_key"] = activePreview
        }

        return jsonOutcome(root)
    }

    static func handleUpdateWebSearch(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        var wsConfig = await MainActor.run { LCMCPClientManager.shared.webSearchConfig }

        var changes: [String] = []
        var errors: [String] = []

        let providerRaw = trimmedArg(args, "web_search_provider").isEmpty
            ? trimmedArg(args, "provider")
            : trimmedArg(args, "web_search_provider")
        if !providerRaw.isEmpty {
            if let parsed = parseWebSearchProvider(providerRaw) {
                let before = wsConfig.provider.rawValue
                wsConfig.provider = parsed
                changes.append("provider: \(before) -> \(parsed.rawValue)")
            } else {
                let valid = LCWebSearchProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
                errors.append("provider: unknown web search provider '\(providerRaw)'. Allowed: \(valid).")
            }
        }

        if let val = args["custom_base_url"] {
            if case .null = val {
                let before = wsConfig.customBaseURL
                wsConfig.customBaseURL = ""
                changes.append("custom_base_url: '\(before)' -> ''")
            } else if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    let before = wsConfig.customBaseURL
                    wsConfig.customBaseURL = ""
                    changes.append("custom_base_url: '\(before)' -> ''")
                } else {
                    do {
                        let validated = try validateEndpointURL(trimmed)
                        let before = wsConfig.customBaseURL
                        wsConfig.customBaseURL = validated.absoluteString
                        changes.append("custom_base_url: '\(before)' -> '\(validated.absoluteString)'")
                    } catch {
                        errors.append("custom_base_url: \(error.localizedDescription)")
                    }
                }
            } else {
                errors.append("custom_base_url: expected string or null.")
            }
        }

        if let val = args["default_max_results"] {
            if let raw = val.intValue {
                let clamped = min(max(1, raw), 15)
                let before = wsConfig.defaultMaxResults
                wsConfig.defaultMaxResults = clamped
                let note = clamped != raw ? " (clamped from \(raw))" : ""
                changes.append("default_max_results: \(before) -> \(clamped)\(note)")
            } else {
                errors.append("default_max_results: expected integer (1...15).")
            }
        }

        let rawAPIKey = args["api_key"]?.stringValue
        var pendingKeyToSave: String? = nil
        if let rawAPIKey {
            let cleaned = LCAgentKeychain.sanitizeSecret(rawAPIKey)
            if cleaned.isEmpty {
                errors.append("api_key: must be non-empty when provided. Use delete_credential(confirm: true, web_search_provider: ...) to delete a stored key.")
            } else {
                pendingKeyToSave = cleaned
            }
        }

        if !errors.isEmpty {
            return errorOutcome(
                LCAgentKeychain.scrubSecrets(
                    from: "Web search settings update rejected (no changes applied):\n" + errors.map { "- \($0)" }.joined(separator: "\n")
                )
            )
        }

        guard !changes.isEmpty || pendingKeyToSave != nil else {
            return errorOutcome("Provide at least one field to update: web_search_provider (or provider), custom_base_url, default_max_results, or api_key.")
        }

        let finalWSConfig = wsConfig
        await MainActor.run {
            LCMCPClientManager.shared.updateWebSearchConfig(finalWSConfig)
        }

        if let keyToSave = pendingKeyToSave {
            do {
                try LCAgentKeychain.saveWebSearchAPIKey(keyToSave, for: finalWSConfig.provider)
                let preview = LCAgentKeychain.maskedWebSearchAPIKeyPreview(for: finalWSConfig.provider) ?? "••••"
                changes.append("api_key (\(finalWSConfig.provider.rawValue)): saved in Keychain (preview: \(preview))")
            } catch {
                return errorOutcome("Saved web search config, but failed to store API key: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
            }
        }

        let summary = "Updated Live Web Search configuration:\n" + changes.map { "- \($0)" }.joined(separator: "\n")
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: summary))
    }

    // MARK: - Model Catalog Formatting

    private static func formatModelsOutcome(
        provider: LCAgentProviderKind,
        selectedModelID: String,
        models: [LCAgentModelOption],
        isFallback: Bool,
        lastFetched: Date?,
        fetchError: String?,
        headerPrefix: String
    ) -> LCAgentToolExecutionOutcome {
        var lines: [String] = [
            headerPrefix,
            "- selected_model: \(selectedModelID)",
            "- source: \(isFallback ? "fallback_builtin" : "live_catalog")",
            "- count: \(models.count)"
        ]
        if let lastFetched {
            lines.append("- last_fetched_at: \(formatISO8601(lastFetched))")
        }
        if let fetchError, !fetchError.isEmpty {
            lines.append("- fetch_error: \(LCAgentKeychain.scrubSecrets(from: fetchError))")
        }
        lines.append("- models:")
        for model in models.prefix(120) {
            let activeMark = (model.id == selectedModelID) ? " [ACTIVE]" : ""
            lines.append(
                "  - \(model.id) (\(model.displayName)) | ctx=\(model.contextWindow) | thinking=\(model.supportsThinking) | vision=\(model.supportsVision)\(activeMark)"
            )
        }
        if models.count > 120 {
            lines.append("  … and \(models.count - 120) more model(s).")
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")))
    }
}
