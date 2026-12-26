//
//  LCAgentSelfConfigTools.swift
//  LiveContainerSwiftUI
//
//  Agent-driven self-configuration tool (`agent_settings`) for managing AI provider
//  settings, model selection & catalog refresh, connection testing, Keychain-backed
//  credentials (provider API keys, AWS SigV4, OAuth tokens, Web Search keys), and
//  Live Web Search provider configuration.
//

import Foundation

enum LCAgentSelfConfigTools {
    private static let blockedMetadataHosts: Set<String> = [
        "169.254.169.254",
        "169.254.170.2",
        "169.254.169.253",
        "169.254.169.123",
        "100.100.100.200",
        "fd00:ec2::254",
        "metadata.google.internal",
        "metadata.goog",
        "metadata",
        "instance-data"
    ]

    // MARK: - Tool Definition

    static let agentSettingsToolDefinition = LCAgentToolDefinition(
        name: "agent_settings",
        description: "Inspect and configure the AI Agent's provider, model, behavior, credentials (stored securely in Keychain; never echoed back), and Live Web Search provider settings. Supports reading full config/credential presence ('get'), updating provider/model/behavior ('update'), listing/refreshing models ('list_models', 'refresh_models'), testing live connectivity ('test_connection'), saving or deleting credentials ('set_credential', 'delete_credential' with confirm=true), and managing web search ('get_web_search', 'update_web_search').",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    [
                        "get",
                        "update",
                        "list_models",
                        "refresh_models",
                        "test_connection",
                        "set_credential",
                        "delete_credential",
                        "get_web_search",
                        "update_web_search"
                    ],
                    "Self-configuration action to perform."
                ),
                "provider": prop("string", "AI provider ID (anthropic, openAI, gemini, awsBedrock, azureOpenAI, xAI, groq, mistral, deepSeek, openRouter, custom, appleFoundationModels) for list_models, refresh_models, test_connection, set_credential, or delete_credential."),
                "active_provider": prop("string", "New active AI provider ID (for 'update')."),
                "model_id": prop("string", "Model ID to select for the active provider (for 'update', or optional test override for 'test_connection')."),
                "custom_base_url": prop("string", "Custom/local endpoint URL (for 'update') or self-hosted SearXNG base URL (for 'update_web_search')."),
                "custom_wire_format": enumProp(
                    ["openAIChat", "openAIResponses", "claudeMessages", "geminiNative", "awsBedrockConverse", "appleOnDevice"],
                    "Wire format for the custom provider ('update')."
                ),
                "custom_auth_mode": enumProp(
                    ["none", "bearer", "xAPIKey", "customHeader", "oauthPKCE"],
                    "Auth mode for the custom provider ('update')."
                ),
                "custom_auth_header_name": prop("string", "Custom HTTP auth header name when custom_auth_mode is 'customHeader' ('update')."),
                "enable_thinking": prop("boolean", "Enable extended thinking / reasoning ('update')."),
                "reasoning_effort": enumProp(
                    ["auto", "off", "minimal", "low", "medium", "high", "xhigh", "max"],
                    "Reasoning effort level ('update': auto, off, minimal, low, medium, high, xhigh, max; 'none' aliases 'off')."
                ),
                "max_turns": prop("integer", "Maximum autonomous tool turns per run, 0 = unlimited, otherwise clamped 1...1000 ('update')."),
                "auto_checkpoint": prop("boolean", "Automatically create APFS project checkpoints before edits ('update')."),
                "allow_local_network_inspection": prop("boolean", "Allow the agent to read host iOS/LAN network interfaces via 'network_inspect' ('update'; off by default)."),
                "agent_mode": enumProp(["build", "plan", "auto"], "Primary agent mode ('update'): 'build' (default), 'plan' (read-only), or 'auto' (autonomous within explicit confirm gates)."),
                "openai_use_responses_api": prop("boolean", "Use OpenAI Responses API instead of Chat Completions ('update')."),
                "openai_organization": prop("string", "Optional OpenAI Organization ID header ('update'; '' clears)."),
                "openai_project": prop("string", "Optional OpenAI Project ID header ('update'; '' clears)."),
                "enable_anthropic_prompt_caching": prop("boolean", "Enable Anthropic prompt caching ('update')."),
                "aws_region": prop("string", "AWS Bedrock region, e.g. 'us-east-1' ('update')."),
                "aws_auth_mode": enumProp(["bearer", "awsSigV4"], "AWS Bedrock auth mode ('update')."),
                "azure_endpoint_url": prop("string", "Azure OpenAI endpoint URL ('update'; '' clears)."),
                "azure_auth_mode": enumProp(["customHeader", "bearer"], "Azure OpenAI auth mode ('update')."),
                "azure_use_responses_api": prop("boolean", "Use Responses API for Azure OpenAI ('update')."),
                "fallback_provider": prop("string", "Optional fallback AI provider ID ('update'; '' or 'none' clears)."),
                "fallback_model_id": prop("string", "Optional fallback model ID ('update'; '' clears)."),
                "api_key": prop("string", "Provider or web search API key to save in Keychain ('set_credential' or 'update_web_search'). Never echoed back."),
                "aws_access_key_id": prop("string", "AWS Access Key ID for Bedrock SigV4 ('set_credential')."),
                "aws_secret_access_key": prop("string", "AWS Secret Access Key for Bedrock SigV4 ('set_credential')."),
                "aws_session_token": prop("string", "Optional temporary AWS Session Token ('set_credential')."),
                "credential_type": enumProp(
                    ["api_key", "aws", "oauth", "web_search"],
                    "Optional target credential kind for 'delete_credential' (inferred if omitted)."
                ),
                "oauth_account": prop("string", "Optional OAuth token account name for 'delete_credential' (default 'custom')."),
                "web_search_provider": enumProp(
                    ["duckduckgo", "brave", "tavily", "exa", "serper", "searxng"],
                    "Web search provider for 'update_web_search', 'set_credential', or 'delete_credential'."
                ),
                "default_max_results": prop("integer", "Default web search result count, clamped 1...15 ('update_web_search')."),
                "confirm": prop("boolean", "Must be explicitly true for destructive 'delete_credential'.")
            ],
            required: ["action"]
        ),
        executionMode: .serialMutating,
        group: .core,
        deferLoading: false
    )

    static var toolDefinitions: [LCAgentToolDefinition] {
        [agentSettingsToolDefinition]
    }

    // MARK: - Execution Dispatcher

    static func execute(
        toolCall: LCAgentToolCall
    ) async -> LCAgentToolExecutionOutcome? {
        guard toolCall.name == "agent_settings" else { return nil }
        let args = toolCall.decodedArguments() ?? [:]
        return await executeAgentSettings(args: args)
    }

    static func executeAgentSettings(
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "get":
            return await handleGet()
        case "update":
            return await handleUpdate(args: args)
        case "list_models":
            return await handleListModels(args: args)
        case "refresh_models":
            return await handleRefreshModels(args: args)
        case "test_connection":
            return await handleTestConnection(args: args)
        case "set_credential":
            return await handleSetCredential(args: args)
        case "delete_credential":
            return await handleDeleteCredential(args: args)
        case "get_web_search":
            return await handleGetWebSearch()
        case "update_web_search":
            return await handleUpdateWebSearch(args: args)
        default:
            return errorOutcome(
                "Unknown agent_settings action '\(action)'. Allowed: get, update, list_models, refresh_models, test_connection, set_credential, delete_credential, get_web_search, update_web_search."
            )
        }
    }

    // MARK: - Primary Config Read & Update Actions

    private static func handleGet() async -> LCAgentToolExecutionOutcome {
        await LCAgentSessionManager.shared.waitUntilLoaded()
        let (effectiveConfig, wsConfig) = await MainActor.run { () -> (LCAgentProviderConfig, LCWebSearchConfig) in
            (LCAgentSessionManager.shared.config, LCMCPClientManager.shared.webSearchConfig)
        }

        var extraHeadersRedacted: [String: [[String: String]]] = [:]
        for (providerKey, headers) in effectiveConfig.extraHeadersByProvider where !headers.isEmpty {
            extraHeadersRedacted[providerKey] = headers.map { header in
                let trimmedVal = header.value.trimmingCharacters(in: .whitespacesAndNewlines)
                return [
                    "name": header.name,
                    "value": trimmedVal.isEmpty ? "" : "[REDACTED]"
                ]
            }
        }

        var credentialsByProvider: [String: [String: Any]] = [:]
        for provider in LCAgentProviderKind.allCases {
            var entry: [String: Any] = [
                "display_name": provider.displayName,
                "requires_api_key": provider.requiresAPIKey,
                "has_key": LCAgentKeychain.hasAPIKey(for: provider)
            ]
            if let preview = LCAgentKeychain.maskedAPIKeyPreview(for: provider) {
                entry["masked_preview"] = preview
            }
            if provider == .awsBedrock {
                entry["has_aws_credentials"] = LCAgentKeychain.hasAWSCredentials()
                if let awsPreview = LCAgentKeychain.maskedAWSAccessKeyPreview() {
                    entry["masked_aws_access_key"] = awsPreview
                }
            }
            if provider == .custom {
                entry["has_oauth_token"] = LCAgentKeychain.hasOAuthToken(account: "custom")
                if let expiry = LCAgentKeychain.loadOAuthTokenExpiry(account: "custom") {
                    entry["oauth_expires_at"] = formatISO8601(expiry)
                }
            }
            credentialsByProvider[provider.rawValue] = entry
        }
        credentialsByProvider["active_profile"] = [
            "id": effectiveConfig.activeProfileID ?? "",
            "display_name": effectiveConfig.displayName
        ]

        var webSearchDict: [String: Any] = [
            "provider": wsConfig.provider.rawValue,
            "provider_display_name": wsConfig.provider.displayName,
            "custom_base_url": wsConfig.customBaseURL,
            "default_max_results": wsConfig.defaultMaxResults,
            "has_api_key": LCAgentKeychain.hasWebSearchAPIKey(for: wsConfig.provider)
        ]
        if let wsPreview = LCAgentKeychain.maskedWebSearchAPIKeyPreview(for: wsConfig.provider) {
            webSearchDict["masked_api_key"] = wsPreview
        }

        let oauthDict: [String: Any] = [
            "authorization_endpoint": effectiveConfig.oauthConfig.authorizationEndpoint,
            "token_endpoint": effectiveConfig.oauthConfig.tokenEndpoint,
            "client_id": effectiveConfig.oauthConfig.clientID,
            "redirect_uri": effectiveConfig.oauthConfig.redirectURI,
            "scope": effectiveConfig.oauthConfig.scope,
            "has_oauth_token": LCAgentKeychain.hasOAuthToken(account: "custom")
        ]

        let root: [String: Any] = [
            "active_provider": effectiveConfig.activeProvider.rawValue,
            "active_provider_display_name": effectiveConfig.displayName,
            "active_profile_display_name": effectiveConfig.displayName,
            "selected_model": effectiveConfig.selectedModelID,
            "selected_model_by_provider": effectiveConfig.selectedModelByProvider,
            "resolved_base_url": effectiveConfig.resolvedBaseURL,
            "active_wire_format": effectiveConfig.activeWireFormat.rawValue,
            "effective_auth_mode": effectiveConfig.effectiveAuthMode.rawValue,
            "custom_base_url": effectiveConfig.customBaseURL,
            "custom_wire_format": effectiveConfig.customWireFormat.rawValue,
            "custom_auth_mode": effectiveConfig.customAuthMode.rawValue,
            "custom_auth_header_name": effectiveConfig.customAuthHeaderName,
            "oauth_config": oauthDict,
            "enable_thinking": effectiveConfig.enableThinking,
            "reasoning_effort": effectiveConfig.reasoningEffort.rawValue,
            "max_turns": effectiveConfig.maxTurns,
            "auto_checkpoint": effectiveConfig.autoCheckpoint,
            "allow_local_network_inspection": effectiveConfig.allowLocalNetworkInspection,
            "agent_mode": effectiveConfig.agentMode.rawValue,
            "openai_use_responses_api": effectiveConfig.openAIUseResponsesAPI,
            "openai_organization": effectiveConfig.openAIOrganization,
            "openai_project": effectiveConfig.openAIProject,
            "enable_anthropic_prompt_caching": effectiveConfig.enableAnthropicPromptCaching,
            "aws_region": effectiveConfig.normalizedAWSRegion,
            "aws_auth_mode": effectiveConfig.awsAuthMode.rawValue,
            "azure_endpoint_url": effectiveConfig.azureEndpointURL,
            "azure_auth_mode": effectiveConfig.azureAuthMode.rawValue,
            "azure_use_responses_api": effectiveConfig.azureUseResponsesAPI,
            "fallback_provider": effectiveConfig.fallbackProvider?.rawValue ?? "",
            "fallback_model_id": effectiveConfig.fallbackModelId,
            "extra_headers_by_provider": extraHeadersRedacted,
            "credentials": credentialsByProvider,
            "web_search": webSearchDict
        ]

        return jsonOutcome(root)
    }

    private static func handleUpdate(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        await LCAgentSessionManager.shared.waitUntilLoaded()
        var updated = await MainActor.run { LCAgentSessionManager.shared.config }

        var changes: [String] = []
        var errors: [String] = []

        // Apply active_provider first so model_id targets the newly selected provider.
        if let rawProvider = args["active_provider"]?.stringValue {
            let trimmed = rawProvider.trimmingCharacters(in: .whitespacesAndNewlines)
            if let parsed = parseProviderKind(trimmed) {
                let before = updated.activeProvider.rawValue
                updated.activeProvider = parsed
                changes.append("active_provider: \(before) -> \(parsed.rawValue)")
            } else {
                let valid = LCAgentProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
                errors.append("active_provider: unknown provider '\(trimmed)'. Allowed: \(valid).")
            }
        } else if args["active_provider"] != nil {
            errors.append("active_provider: expected string.")
        }

        if let val = args["model_id"] {
            if case .null = val {
                let before = updated.selectedModelID
                updated.selectedModelID = ""
                changes.append("model_id: \(before) -> \(updated.selectedModelID) (default)")
            } else if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let before = updated.selectedModelID
                updated.selectedModelID = trimmed
                changes.append("model_id (\(updated.activeProvider.rawValue)): \(before) -> \(updated.selectedModelID)")
            } else {
                errors.append("model_id: expected string or null.")
            }
        }

        if let val = args["custom_base_url"] {
            if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    let before = updated.customBaseURL
                    updated.customBaseURL = ""
                    changes.append("custom_base_url: '\(before)' -> ''")
                } else {
                    do {
                        let validated = try validateEndpointURL(trimmed)
                        let before = updated.customBaseURL
                        updated.customBaseURL = validated.absoluteString
                        changes.append("custom_base_url: '\(before)' -> '\(validated.absoluteString)'")
                    } catch {
                        errors.append("custom_base_url: \(error.localizedDescription)")
                    }
                }
            } else {
                errors.append("custom_base_url: expected string.")
            }
        }

        if let val = args["custom_wire_format"] {
            if let raw = val.stringValue, let parsed = parseWireFormat(raw) {
                let before = updated.customWireFormat.rawValue
                updated.customWireFormat = parsed
                changes.append("custom_wire_format: \(before) -> \(parsed.rawValue)")
            } else {
                let valid = LCAgentWireFormat.allCases.map(\.rawValue).joined(separator: ", ")
                errors.append("custom_wire_format: invalid value. Allowed: \(valid).")
            }
        }

        if let val = args["custom_auth_mode"] {
            if let raw = val.stringValue,
               let parsed = parseAuthMode(raw),
               LCAgentAuthMode.customEndpointCases.contains(parsed) {
                let before = updated.customAuthMode.rawValue
                updated.customAuthMode = parsed
                changes.append("custom_auth_mode: \(before) -> \(parsed.rawValue)")
            } else {
                let valid = LCAgentAuthMode.customEndpointCases.map(\.rawValue).joined(separator: ", ")
                errors.append("custom_auth_mode: invalid value. Allowed: \(valid).")
            }
        }

        if let val = args["custom_auth_header_name"] {
            if let raw = val.stringValue {
                let sanitized = LCAgentKeychain.sanitizeHeaderName(raw, fallback: "X-API-Key")
                let before = updated.customAuthHeaderName
                updated.customAuthHeaderName = sanitized
                changes.append("custom_auth_header_name: \(before) -> \(sanitized)")
            } else {
                errors.append("custom_auth_header_name: expected string.")
            }
        }

        if let val = args["enable_thinking"] {
            if let flag = val.boolValue {
                let before = updated.enableThinking
                updated.enableThinking = flag
                changes.append("enable_thinking: \(before) -> \(flag)")
            } else {
                errors.append("enable_thinking: expected boolean.")
            }
        }

        if let val = args["reasoning_effort"] {
            if let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               let parsed = parseReasoningEffort(raw) {
                let before = updated.reasoningEffort.rawValue
                updated.reasoningEffort = parsed
                changes.append("reasoning_effort: \(before) -> \(parsed.rawValue)")
            } else {
                errors.append("reasoning_effort: expected 'auto', 'off', 'minimal', 'low', 'medium', 'high', 'xhigh', or 'max'.")
            }
        }

        if let val = args["max_turns"] {
            if let raw = val.intValue {
                let clamped = min(max(0, raw), 1000)
                let before = updated.maxTurns
                updated.maxTurns = clamped
                let note = clamped != raw ? " (clamped from \(raw))" : ""
                changes.append("max_turns: \(before) -> \(clamped == 0 ? "unlimited" : "\(clamped)")\(note)")
            } else {
                errors.append("max_turns: expected integer (0...1000; 0 = unlimited).")
            }
        }

        if let val = args["auto_checkpoint"] {
            if let flag = val.boolValue {
                let before = updated.autoCheckpoint
                updated.autoCheckpoint = flag
                changes.append("auto_checkpoint: \(before) -> \(flag)")
            } else {
                errors.append("auto_checkpoint: expected boolean.")
            }
        }

        if let val = args["allow_local_network_inspection"] {
            if let flag = val.boolValue {
                let before = updated.allowLocalNetworkInspection
                updated.allowLocalNetworkInspection = flag
                changes.append("allow_local_network_inspection: \(before) -> \(flag)")
            } else {
                errors.append("allow_local_network_inspection: expected boolean.")
            }
        }

        if let val = args["agent_mode"] {
            if let raw = val.stringValue.flatMap({ LCAgentMode(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }) {
                let before = updated.agentMode.rawValue
                updated.agentMode = raw
                changes.append("agent_mode: \(before) -> \(raw.rawValue)")
            } else {
                errors.append("agent_mode: expected 'build', 'plan', or 'auto'.")
            }
        }

        if let val = args["openai_use_responses_api"] {
            if let flag = val.boolValue {
                let before = updated.openAIUseResponsesAPI
                updated.openAIUseResponsesAPI = flag
                changes.append("openai_use_responses_api: \(before) -> \(flag)")
            } else {
                errors.append("openai_use_responses_api: expected boolean.")
            }
        }

        if let val = args["openai_organization"] {
            if case .null = val {
                let before = updated.openAIOrganization
                updated.openAIOrganization = ""
                changes.append("openai_organization: '\(before)' -> ''")
            } else if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let before = updated.openAIOrganization
                updated.openAIOrganization = trimmed
                changes.append("openai_organization: '\(before)' -> '\(trimmed)'")
            } else {
                errors.append("openai_organization: expected string or null.")
            }
        }

        if let val = args["openai_project"] {
            if case .null = val {
                let before = updated.openAIProject
                updated.openAIProject = ""
                changes.append("openai_project: '\(before)' -> ''")
            } else if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let before = updated.openAIProject
                updated.openAIProject = trimmed
                changes.append("openai_project: '\(before)' -> '\(trimmed)'")
            } else {
                errors.append("openai_project: expected string or null.")
            }
        }

        if let val = args["enable_anthropic_prompt_caching"] {
            if let flag = val.boolValue {
                let before = updated.enableAnthropicPromptCaching
                updated.enableAnthropicPromptCaching = flag
                changes.append("enable_anthropic_prompt_caching: \(before) -> \(flag)")
            } else {
                errors.append("enable_anthropic_prompt_caching: expected boolean.")
            }
        }

        if let val = args["aws_region"] {
            if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let validRegionChars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-")
                if trimmed.isEmpty {
                    let before = updated.awsRegion
                    updated.awsRegion = "us-east-1"
                    changes.append("aws_region: \(before) -> us-east-1 (default)")
                } else if trimmed.unicodeScalars.allSatisfy({ validRegionChars.contains($0) }) {
                    let before = updated.awsRegion
                    updated.awsRegion = trimmed
                    changes.append("aws_region: \(before) -> \(trimmed)")
                } else {
                    errors.append("aws_region: invalid region '\(trimmed)'.")
                }
            } else {
                errors.append("aws_region: expected string.")
            }
        }

        if let val = args["aws_auth_mode"] {
            if let raw = val.stringValue,
               let parsed = parseAuthMode(raw),
               LCAgentAuthMode.awsBedrockCases.contains(parsed) {
                let before = updated.awsAuthMode.rawValue
                updated.awsAuthMode = parsed
                changes.append("aws_auth_mode: \(before) -> \(parsed.rawValue)")
            } else {
                let valid = LCAgentAuthMode.awsBedrockCases.map(\.rawValue).joined(separator: ", ")
                errors.append("aws_auth_mode: invalid value. Allowed: \(valid).")
            }
        }

        if let val = args["azure_endpoint_url"] {
            if case .null = val {
                let before = updated.azureEndpointURL
                updated.azureEndpointURL = ""
                changes.append("azure_endpoint_url: '\(before)' -> ''")
            } else if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    let before = updated.azureEndpointURL
                    updated.azureEndpointURL = ""
                    changes.append("azure_endpoint_url: '\(before)' -> ''")
                } else {
                    do {
                        let validated = try validateEndpointURL(trimmed)
                        let before = updated.azureEndpointURL
                        updated.azureEndpointURL = validated.absoluteString
                        changes.append("azure_endpoint_url: '\(before)' -> '\(validated.absoluteString)'")
                    } catch {
                        errors.append("azure_endpoint_url: \(error.localizedDescription)")
                    }
                }
            } else {
                errors.append("azure_endpoint_url: expected string or null.")
            }
        }

        if let val = args["azure_auth_mode"] {
            if let raw = val.stringValue,
               let parsed = parseAuthMode(raw),
               LCAgentAuthMode.azureOpenAICases.contains(parsed) {
                let before = updated.azureAuthMode.rawValue
                updated.azureAuthMode = parsed
                changes.append("azure_auth_mode: \(before) -> \(parsed.rawValue)")
            } else {
                let valid = LCAgentAuthMode.azureOpenAICases.map(\.rawValue).joined(separator: ", ")
                errors.append("azure_auth_mode: invalid value. Allowed: \(valid).")
            }
        }

        if let val = args["azure_use_responses_api"] {
            if let flag = val.boolValue {
                let before = updated.azureUseResponsesAPI
                updated.azureUseResponsesAPI = flag
                changes.append("azure_use_responses_api: \(before) -> \(flag)")
            } else {
                errors.append("azure_use_responses_api: expected boolean.")
            }
        }

        if let val = args["fallback_provider"] {
            if case .null = val {
                let before = updated.fallbackProvider?.rawValue ?? "(none)"
                updated.fallbackProvider = nil
                changes.append("fallback_provider: \(before) -> (none)")
            } else if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed.lowercased() == "none" {
                    let before = updated.fallbackProvider?.rawValue ?? "(none)"
                    updated.fallbackProvider = nil
                    changes.append("fallback_provider: \(before) -> (none)")
                } else if let parsed = parseProviderKind(trimmed) {
                    let before = updated.fallbackProvider?.rawValue ?? "(none)"
                    updated.fallbackProvider = parsed
                    changes.append("fallback_provider: \(before) -> \(parsed.rawValue)")
                } else {
                    let valid = LCAgentProviderKind.allCases.map(\.rawValue).joined(separator: ", ")
                    errors.append("fallback_provider: unknown provider '\(trimmed)'. Allowed: \(valid), or ''/'none'.")
                }
            } else {
                errors.append("fallback_provider: expected string or null.")
            }
        }

        if let val = args["fallback_model_id"] {
            if case .null = val {
                let before = updated.fallbackModelId
                updated.fallbackModelId = ""
                changes.append("fallback_model_id: '\(before)' -> ''")
            } else if let raw = val.stringValue {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let before = updated.fallbackModelId
                updated.fallbackModelId = trimmed
                changes.append("fallback_model_id: '\(before)' -> '\(trimmed)'")
            } else {
                errors.append("fallback_model_id: expected string or null.")
            }
        }

        if !errors.isEmpty {
            return errorOutcome(
                LCAgentKeychain.scrubSecrets(
                    from: "Agent settings update rejected (no changes applied):\n" + errors.map { "- \($0)" }.joined(separator: "\n")
                )
            )
        }

        guard !changes.isEmpty else {
            return errorOutcome("Provide at least one setting field to update (e.g. active_provider, model_id, enable_thinking, reasoning_effort, max_turns, auto_checkpoint, etc.).")
        }

        let finalConfig = updated
        await MainActor.run {
            LCAgentSessionManager.shared.saveConfig(finalConfig, refreshCatalogIfChanged: true)
        }

        let summary = "Updated AI Agent configuration:\n" + changes.map { "- \($0)" }.joined(separator: "\n")
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: summary))
    }

    // MARK: - Shared Formatting & Parsing Helpers

    static func validateEndpointURL(_ raw: String) throws -> URL {
        let url = try LCAgentEndpointValidator.validate(raw)
        if let host = url.host?.lowercased() {
            var normalized = host
            if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
                normalized = String(normalized.dropFirst().dropLast())
            }
            if normalized.hasSuffix(".") {
                normalized = String(normalized.dropLast())
            }
            if blockedMetadataHosts.contains(normalized) || normalized.hasPrefix("169.254.") {
                throw LCAgentError.invalidEndpointURL(
                    "Blocked cloud metadata or link-local SSRF host '\(normalized)'."
                )
            }
        }
        return url
    }

    static func parseProviderKind(_ raw: String) -> LCAgentProviderKind? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = LCAgentProviderKind(rawValue: trimmed) {
            return exact
        }
        let norm = canonicalKey(trimmed)
        for candidate in LCAgentProviderKind.allCases {
            if canonicalKey(candidate.rawValue) == norm || canonicalKey(candidate.displayName) == norm {
                return candidate
            }
        }
        switch norm {
        case "claude": return .anthropic
        case "google", "googlegemini": return .gemini
        case "bedrock": return .awsBedrock
        case "azure": return .azureOpenAI
        case "grok": return .xAI
        case "local", "ollama", "lmstudio": return .custom
        case "apple", "appleondevice", "foundationmodels": return .appleFoundationModels
        default: return nil
        }
    }

    private static func parseReasoningEffort(_ raw: String) -> LCAgentReasoningEffort? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "auto":
            return .auto
        case "off", "none", "disabled":
            return .off
        case "minimal", "min":
            return .minimal
        case "low":
            return .low
        case "medium", "med":
            return .medium
        case "high":
            return .high
        case "xhigh", "x-high", "x_high", "extra_high", "extrahigh":
            return .xhigh
        case "max":
            return .max
        default:
            return LCAgentReasoningEffort(rawValue: normalized)
        }
    }

    private static func parseWireFormat(_ raw: String) -> LCAgentWireFormat? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = LCAgentWireFormat(rawValue: trimmed) {
            return exact
        }
        let norm = canonicalKey(trimmed)
        return LCAgentWireFormat.allCases.first { canonicalKey($0.rawValue) == norm }
    }

    private static func parseAuthMode(_ raw: String) -> LCAgentAuthMode? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = LCAgentAuthMode(rawValue: trimmed) {
            return exact
        }
        let norm = canonicalKey(trimmed)
        return LCAgentAuthMode.allCases.first { canonicalKey($0.rawValue) == norm }
    }

    static func parseWebSearchProvider(_ raw: String) -> LCWebSearchProviderKind? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = LCWebSearchProviderKind(rawValue: trimmed.lowercased()) {
            return exact
        }
        let norm = canonicalKey(trimmed)
        for candidate in LCWebSearchProviderKind.allCases {
            if canonicalKey(candidate.rawValue) == norm || canonicalKey(candidate.shortName) == norm {
                return candidate
            }
        }
        if norm == "ddg" { return .duckDuckGo }
        return nil
    }

    private static func canonicalKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
            .lowercased()
    }

    static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func jsonOutcome(_ object: [String: Any]) -> LCAgentToolExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to serialize agent_settings response.")
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: text))
    }

    static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: message), isError: true)
    }

    private static func schema(
        properties: [String: LCJSONValue],
        required: [String]
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description)
        ])
    }
}
