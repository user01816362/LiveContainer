//
//  LCAgentProviderModels.swift
//  LiveContainerSwiftUI
//
//  Provider authentication, reasoning effort, wire-format, OAuth, and configuration models.
//

import Foundation

// MARK: - Providers, Auth Modes & Wire Formats

enum LCAgentAuthMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case none
    case bearer
    case xAPIKey
    case customHeader
    case oauthPKCE
    case awsSigV4

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .none:
            return "None (No Token)"
        case .bearer:
            return "Bearer Token"
        case .xAPIKey:
            return "x-api-key Header"
        case .customHeader:
            return "Custom Header"
        case .oauthPKCE:
            return "OAuth 2.0 (PKCE)"
        case .awsSigV4:
            return "AWS SigV4 (Access Keys)"
        }
    }

    var shortLabel: String {
        switch self {
        case .none:
            return "None"
        case .bearer:
            return "Bearer"
        case .xAPIKey:
            return "x-api-key"
        case .customHeader:
            return "Custom"
        case .oauthPKCE:
            return "OAuth"
        case .awsSigV4:
            return "SigV4"
        }
    }

    var requiresSecret: Bool {
        switch self {
        case .none, .oauthPKCE:
            return false
        case .bearer, .xAPIKey, .customHeader, .awsSigV4:
            return true
        }
    }

    static var customEndpointCases: [LCAgentAuthMode] {
        [.none, .bearer, .xAPIKey, .customHeader, .oauthPKCE]
    }

    static var remoteBuilderCases: [LCAgentAuthMode] {
        [.none, .bearer, .xAPIKey, .customHeader]
    }

    static var awsBedrockCases: [LCAgentAuthMode] {
        [.bearer, .awsSigV4]
    }

    static var azureOpenAICases: [LCAgentAuthMode] {
        [.customHeader, .bearer]
    }
}

enum LCAgentReasoningEffort: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case auto = "auto"
    case off = "off"
    case minimal = "minimal"
    case low = "low"
    case medium = "medium"
    case high = "high"
    case xhigh = "xhigh"
    case max = "max"

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        switch raw {
        case "auto":
            self = .auto
        case "off", "none", "disabled", "false", "0":
            self = .off
        case "minimal", "min":
            self = .minimal
        case "low":
            self = .low
        case "medium", "med":
            self = .medium
        case "high":
            self = .high
        case "xhigh", "x-high", "x_high", "extra_high", "extrahigh":
            self = .xhigh
        case "max":
            self = .max
        default:
            self = .auto
        }
    }

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto:
            return "Auto"
        case .off:
            return "Off"
        case .minimal:
            return "Minimal"
        case .low:
            return "Low"
        case .medium:
            return "Medium"
        case .high:
            return "High"
        case .xhigh:
            return "X-High"
        case .max:
            return "Max"
        }
    }

    var shortLabel: String {
        switch self {
        case .auto:
            return "Auto"
        case .off:
            return "Off"
        case .minimal:
            return "Min"
        case .low:
            return "Low"
        case .medium:
            return "Med"
        case .high:
            return "High"
        case .xhigh:
            return "XHigh"
        case .max:
            return "Max"
        }
    }

    var subtitle: String {
        switch self {
        case .auto:
            return "Dynamic native thinking — saves tokens"
        case .off:
            return "Disable thinking for fastest replies"
        case .minimal:
            return "Minimal reasoning — lowest latency"
        case .low:
            return "Light reasoning for quick tasks"
        case .medium:
            return "Balanced reasoning depth and speed"
        case .high:
            return "Deep reasoning for complex debugging"
        case .xhigh:
            return "Extended reasoning for hard problems"
        case .max:
            return "Maximum reasoning budget and depth"
        }
    }

    var isDisabled: Bool {
        self == .off
    }

    var openAIValue: String {
        switch self {
        case .off:
            return "none"
        case .minimal:
            return "minimal"
        case .low:
            return "low"
        case .auto, .medium:
            return "medium"
        case .high, .xhigh, .max:
            return "high"
        }
    }

    var geminiLevel: String {
        switch self {
        case .off, .minimal:
            return "MINIMAL"
        case .low:
            return "LOW"
        case .auto, .medium:
            return "MEDIUM"
        case .high, .xhigh, .max:
            return "HIGH"
        }
    }

    var anthropicBudgetTokens: Int {
        switch self {
        case .off:
            return 0
        case .minimal:
            return 1024
        case .low:
            return 2048
        case .auto, .medium:
            return 8192
        case .high:
            return 16384
        case .xhigh:
            return 24576
        case .max:
            return 32768
        }
    }

    func openAIWireValue(forModel modelID: String, isResponsesAPI: Bool) -> String? {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let bare: String
        if let slash = trimmed.lastIndex(of: "/") {
            bare = String(trimmed[trimmed.index(after: slash)...])
        } else {
            bare = trimmed
        }

        let isOSeries = bare == "o1" || bare.hasPrefix("o1-")
            || bare == "o3" || bare.hasPrefix("o3-")
            || bare == "o4" || bare.hasPrefix("o4-")
        let isGPT5OrCodex = bare == "gpt-5"
            || bare.hasPrefix("gpt-5-")
            || bare.hasPrefix("gpt-5.")
            || bare.hasPrefix("gpt-6")
            || bare.hasPrefix("codex-")
            || bare.contains("-codex")
        let supportsNoneEffort = bare.hasPrefix("gpt-5.1")
            || bare.hasPrefix("gpt-5.2")
            || bare.hasPrefix("gpt-5.3")
            || bare.hasPrefix("gpt-5.4")
            || bare.hasPrefix("gpt-5.5")
            || bare.hasPrefix("gpt-5-1")
            || bare.hasPrefix("gpt-5-2")
            || bare.hasPrefix("gpt-5-3")
            || bare.hasPrefix("gpt-5-4")
            || bare.hasPrefix("gpt-6")

        switch self {
        case .auto:
            return nil
        case .off:
            if supportsNoneEffort {
                return "none"
            }
            return nil
        case .minimal:
            if isOSeries || !isGPT5OrCodex {
                return "low"
            }
            return "minimal"
        case .low:
            return "low"
        case .medium:
            return "medium"
        case .high:
            return "high"
        case .xhigh:
            if isOSeries || !isGPT5OrCodex {
                return "high"
            }
            return "xhigh"
        case .max:
            if isOSeries || !isGPT5OrCodex {
                return "high"
            }
            if isResponsesAPI {
                return "max"
            }
            return supportsNoneEffort ? "xhigh" : "high"
        }
    }

    func anthropicAdaptiveEffort(forModel modelID: String) -> String? {
        let lower = modelID.lowercased()
        let supportsXHigh = lower.contains("4-7") || lower.contains("4.7")
            || lower.contains("4-8") || lower.contains("4.8")
            || lower.contains("4-9") || lower.contains("4.9")
            || lower.contains("claude-5") || lower.contains("claude-opus-5")
            || lower.contains("claude-sonnet-5") || lower.contains("claude-haiku-5")
            || lower.contains("claude-6")

        switch self {
        case .auto, .off:
            return nil
        case .minimal, .low:
            return "low"
        case .medium:
            return "medium"
        case .high:
            return "high"
        case .xhigh:
            return supportsXHigh ? "xhigh" : "high"
        case .max:
            return "max"
        }
    }

    func gemini3Level() -> String? {
        switch self {
        case .auto:
            return nil
        case .off, .minimal:
            return "MINIMAL"
        case .low:
            return "LOW"
        case .medium:
            return "MEDIUM"
        case .high, .xhigh, .max:
            return "HIGH"
        }
    }

    func gemini25Budget(isFlash: Bool) -> Int {
        switch self {
        case .auto:
            return -1
        case .off:
            return isFlash ? 0 : 1024
        case .minimal:
            return 1024
        case .low:
            return 2048
        case .medium:
            return 8192
        case .high:
            return 16384
        case .xhigh:
            return 20480
        case .max:
            return 24576
        }
    }

    func openRouterWireEffort() -> String? {
        switch self {
        case .auto:
            return nil
        case .off:
            return "none"
        case .minimal, .low, .medium, .high, .xhigh, .max:
            return rawValue
        }
    }
}

struct LCAgentExtraHeader: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var name: String
    var value: String

    init(id: UUID = UUID(), name: String = "", value: String = "") {
        self.id = id
        self.name = name
        self.value = value
    }
}

struct LCAgentCredentialOverride: Sendable {
    let secret: String?
    let authMode: LCAgentAuthMode?
    let customHeaderName: String?
    let awsAccessKeyID: String?
    let awsSecretAccessKey: String?
    let awsSessionToken: String?
    let awsRegion: String?

    init(
        secret: String? = nil,
        authMode: LCAgentAuthMode? = nil,
        customHeaderName: String? = nil,
        awsAccessKeyID: String? = nil,
        awsSecretAccessKey: String? = nil,
        awsSessionToken: String? = nil,
        awsRegion: String? = nil
    ) {
        self.secret = secret
        self.authMode = authMode
        self.customHeaderName = customHeaderName
        self.awsAccessKeyID = awsAccessKeyID
        self.awsSecretAccessKey = awsSecretAccessKey
        self.awsSessionToken = awsSessionToken
        self.awsRegion = awsRegion
    }
}

enum LCAgentWireFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case openAIChat
    case openAIResponses
    case claudeMessages
    case geminiNative
    case awsBedrockConverse
    case appleOnDevice

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAIChat:
            return "OpenAI Chat Completions"
        case .openAIResponses:
            return "OpenAI Responses API"
        case .claudeMessages:
            return "Anthropic Messages"
        case .geminiNative:
            return "Google Gemini"
        case .awsBedrockConverse:
            return "AWS Bedrock Converse"
        case .appleOnDevice:
            return "Apple Foundation Models"
        }
    }
}

struct LCAgentOAuthConfig: Codable, Equatable, Sendable {
    var authorizationEndpoint: String
    var tokenEndpoint: String
    var clientID: String
    var redirectURI: String
    var scope: String

    init(
        authorizationEndpoint: String = "",
        tokenEndpoint: String = "",
        clientID: String = "",
        redirectURI: String = "livecontainer://oauth/callback",
        scope: String = "openid profile"
    ) {
        self.authorizationEndpoint = authorizationEndpoint
        self.tokenEndpoint = tokenEndpoint
        self.clientID = clientID
        self.redirectURI = redirectURI
        self.scope = scope
    }

    static let `default` = LCAgentOAuthConfig()
}

struct LCAgentProviderConfig: Codable, Equatable, Sendable {
    var activeProvider: LCAgentProviderKind = .anthropic
    var activeProfileID: String? = nil
    var activeProfileLabel: String = ""
    var customProviderLabel: String = "Custom"
    var selectedModelByProvider: [String: String] = [:]
    var customBaseURL: String = "http://127.0.0.1:11434/v1"
    var customWireFormat: LCAgentWireFormat = .openAIChat
    var customAuthMode: LCAgentAuthMode = .bearer
    var customAuthHeaderName: String = "X-API-Key"
    var oauthConfig: LCAgentOAuthConfig = LCAgentOAuthConfig()
    var enableThinking: Bool = true
    var maxTurns: Int = 30
    var autoCheckpoint: Bool = true
    var reasoningEffort: LCAgentReasoningEffort = .auto
    var openAIUseResponsesAPI: Bool = false
    var openAIOrganization: String = ""
    var openAIProject: String = ""
    var enableAnthropicPromptCaching: Bool = true
    var awsRegion: String = "us-east-1"
    var awsAuthMode: LCAgentAuthMode = .bearer
    var azureEndpointURL: String = ""
    var azureAuthMode: LCAgentAuthMode = .customHeader
    var azureUseResponsesAPI: Bool = false
    var extraHeadersByProvider: [String: [LCAgentExtraHeader]] = [:]
    var fallbackProvider: LCAgentProviderKind? = nil
    var fallbackModelId: String = ""
    /// Privacy gate for host/LAN network inspection by the AI agent. Off by default.
    var allowLocalNetworkInspection: Bool = false
    /// Primary operating mode (Build default; Plan is read-only; Auto reduces routine confirmations).
    var agentMode: LCAgentMode = .build

    init(
        activeProvider: LCAgentProviderKind = .anthropic,
        activeProfileID: String? = nil,
        activeProfileLabel: String = "",
        customProviderLabel: String = "Custom",
        selectedModelByProvider: [String: String] = [:],
        customBaseURL: String = "http://127.0.0.1:11434/v1",
        customWireFormat: LCAgentWireFormat = .openAIChat,
        oauthConfig: LCAgentOAuthConfig = LCAgentOAuthConfig(),
        enableThinking: Bool = true,
        maxTurns: Int = 30,
        autoCheckpoint: Bool = true,
        customAuthMode: LCAgentAuthMode = .bearer,
        customAuthHeaderName: String = "X-API-Key",
        reasoningEffort: LCAgentReasoningEffort = .auto,
        openAIUseResponsesAPI: Bool = false,
        openAIOrganization: String = "",
        openAIProject: String = "",
        enableAnthropicPromptCaching: Bool = true,
        awsRegion: String = "us-east-1",
        awsAuthMode: LCAgentAuthMode = .bearer,
        azureEndpointURL: String = "",
        azureAuthMode: LCAgentAuthMode = .customHeader,
        azureUseResponsesAPI: Bool = false,
        extraHeadersByProvider: [String: [LCAgentExtraHeader]] = [:],
        fallbackProvider: LCAgentProviderKind? = nil,
        fallbackModelId: String = ""
    ) {
        self.activeProvider = activeProvider
        self.activeProfileID = activeProfileID
        self.activeProfileLabel = activeProfileLabel
        self.customProviderLabel = customProviderLabel
        self.selectedModelByProvider = selectedModelByProvider
        self.customBaseURL = customBaseURL
        self.customWireFormat = customWireFormat
        self.customAuthMode = customAuthMode
        self.customAuthHeaderName = customAuthHeaderName
        self.oauthConfig = oauthConfig
        self.enableThinking = enableThinking
        self.maxTurns = maxTurns
        self.autoCheckpoint = autoCheckpoint
        self.reasoningEffort = reasoningEffort
        self.openAIUseResponsesAPI = openAIUseResponsesAPI
        self.openAIOrganization = openAIOrganization
        self.openAIProject = openAIProject
        self.enableAnthropicPromptCaching = enableAnthropicPromptCaching
        self.awsRegion = awsRegion
        self.awsAuthMode = awsAuthMode
        self.azureEndpointURL = azureEndpointURL
        self.azureAuthMode = azureAuthMode
        self.azureUseResponsesAPI = azureUseResponsesAPI
        self.extraHeadersByProvider = extraHeadersByProvider
        self.fallbackProvider = fallbackProvider
        self.fallbackModelId = fallbackModelId
    }

    enum CodingKeys: String, CodingKey {
        case activeProvider
        case activeProfileID
        case activeProfileLabel
        case customProviderLabel
        case selectedModelByProvider
        case customBaseURL
        case customWireFormat
        case customAuthMode
        case customAuthHeaderName
        case oauthConfig
        case enableThinking
        case maxTurns
        case autoCheckpoint
        case reasoningEffort
        case openAIUseResponsesAPI
        case openAIOrganization
        case openAIProject
        case enableAnthropicPromptCaching
        case awsRegion
        case awsAuthMode
        case azureEndpointURL
        case azureAuthMode
        case azureUseResponsesAPI
        case extraHeadersByProvider
        case fallbackProvider
        case fallbackModelId
        case allowLocalNetworkInspection
        case agentMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.activeProvider = try container.decodeIfPresent(LCAgentProviderKind.self, forKey: .activeProvider) ?? .anthropic
        self.activeProfileID = try container.decodeIfPresent(String.self, forKey: .activeProfileID)
        self.activeProfileLabel = try container.decodeIfPresent(String.self, forKey: .activeProfileLabel) ?? ""
        self.customProviderLabel = try container.decodeIfPresent(String.self, forKey: .customProviderLabel) ?? "Custom"
        self.selectedModelByProvider = try container.decodeIfPresent([String: String].self, forKey: .selectedModelByProvider) ?? [:]
        self.customBaseURL = try container.decodeIfPresent(String.self, forKey: .customBaseURL) ?? "http://127.0.0.1:11434/v1"
        self.customWireFormat = try container.decodeIfPresent(LCAgentWireFormat.self, forKey: .customWireFormat) ?? .openAIChat
        self.customAuthMode = try container.decodeIfPresent(LCAgentAuthMode.self, forKey: .customAuthMode) ?? .bearer
        self.customAuthHeaderName = try container.decodeIfPresent(String.self, forKey: .customAuthHeaderName) ?? "X-API-Key"
        self.oauthConfig = try container.decodeIfPresent(LCAgentOAuthConfig.self, forKey: .oauthConfig) ?? LCAgentOAuthConfig()
        self.enableThinking = try container.decodeIfPresent(Bool.self, forKey: .enableThinking) ?? true
        self.maxTurns = try container.decodeIfPresent(Int.self, forKey: .maxTurns) ?? 30
        self.autoCheckpoint = try container.decodeIfPresent(Bool.self, forKey: .autoCheckpoint) ?? true
        self.reasoningEffort = try container.decodeIfPresent(LCAgentReasoningEffort.self, forKey: .reasoningEffort) ?? .auto
        self.openAIUseResponsesAPI = try container.decodeIfPresent(Bool.self, forKey: .openAIUseResponsesAPI) ?? false
        self.openAIOrganization = try container.decodeIfPresent(String.self, forKey: .openAIOrganization) ?? ""
        self.openAIProject = try container.decodeIfPresent(String.self, forKey: .openAIProject) ?? ""
        self.enableAnthropicPromptCaching = try container.decodeIfPresent(Bool.self, forKey: .enableAnthropicPromptCaching) ?? true
        self.awsRegion = try container.decodeIfPresent(String.self, forKey: .awsRegion) ?? "us-east-1"
        self.awsAuthMode = try container.decodeIfPresent(LCAgentAuthMode.self, forKey: .awsAuthMode) ?? .bearer
        self.azureEndpointURL = try container.decodeIfPresent(String.self, forKey: .azureEndpointURL) ?? ""
        self.azureAuthMode = try container.decodeIfPresent(LCAgentAuthMode.self, forKey: .azureAuthMode) ?? .customHeader
        self.azureUseResponsesAPI = try container.decodeIfPresent(Bool.self, forKey: .azureUseResponsesAPI) ?? false
        self.extraHeadersByProvider = try container.decodeIfPresent([String: [LCAgentExtraHeader]].self, forKey: .extraHeadersByProvider) ?? [:]
        self.fallbackProvider = try container.decodeIfPresent(LCAgentProviderKind.self, forKey: .fallbackProvider)
        self.fallbackModelId = try container.decodeIfPresent(String.self, forKey: .fallbackModelId) ?? ""
        self.allowLocalNetworkInspection = try container.decodeIfPresent(Bool.self, forKey: .allowLocalNetworkInspection) ?? false
        self.agentMode = try container.decodeIfPresent(LCAgentMode.self, forKey: .agentMode) ?? .build
    }

    func resolvedForFallback() -> LCAgentProviderConfig? {
        let trimmed = fallbackModelId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let targetProvider = fallbackProvider ?? activeProvider
        let currentModel = selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if targetProvider == activeProvider && trimmed == currentModel {
            return nil
        }
        var copy = self
        copy.activeProvider = targetProvider
        copy.selectedModelByProvider[targetProvider.rawValue] = trimmed
        copy.fallbackProvider = nil
        copy.fallbackModelId = ""
        return copy
    }

    static func isOpenAIResponsesOnlyModel(_ modelID: String) -> Bool {
        let normalized = modelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return false }
        let exactOrPrefixMatches = [
            "o3-pro",
            "gpt-5-pro",
            "gpt-5.2-pro",
            "gpt-5-codex",
            "gpt-5.1-codex",
            "gpt-5.2-codex",
            "computer-use-preview"
        ]
        if exactOrPrefixMatches.contains(where: { normalized == $0 || normalized.hasPrefix($0 + "-") }) {
            return true
        }
        if normalized.contains("-codex") {
            return true
        }
        if (normalized.hasPrefix("gpt-5") || normalized.hasPrefix("o3") || normalized.hasPrefix("o4")) && normalized.contains("-pro") {
            return true
        }
        return false
    }

    var selectedModelID: String {
        get {
            let candidates = [profileKey, activeProvider.rawValue]
            for key in candidates {
                if let explicit = selectedModelByProvider[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !explicit.isEmpty {
                    return explicit
                }
            }
            return activeProvider.defaultModelID
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                selectedModelByProvider.removeValue(forKey: profileKey)
            } else {
                selectedModelByProvider[profileKey] = trimmed
            }
        }
    }

    var activeExtraHeaders: [LCAgentExtraHeader] {
        get {
            extraHeadersByProvider[profileKey] ?? extraHeadersByProvider[activeProvider.rawValue] ?? []
        }
        set {
            if newValue.isEmpty {
                extraHeadersByProvider.removeValue(forKey: profileKey)
            } else {
                extraHeadersByProvider[profileKey] = newValue
            }
        }
    }

    func sanitizedExtraHeaders() -> [String: String] {
        var result: [String: String] = [:]
        var canonicalKeyByLower: [String: String] = [:]

        for header in activeExtraHeaders {
            let name = LCAgentKeychain.sanitizeHeaderName(header.name, fallback: "")
            guard !name.isEmpty else { continue }

            let cleanedValue = String(
                header.value.unicodeScalars.filter { scalar in
                    scalar != "\r" && scalar != "\n" && !CharacterSet.controlCharacters.contains(scalar)
                }
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanedValue.isEmpty else { continue }

            let lower = name.lowercased()
            if lower == "anthropic-beta" {
                let key = canonicalKeyByLower[lower] ?? "anthropic-beta"
                canonicalKeyByLower[lower] = key
                if let existing = result[key], !existing.isEmpty {
                    result[key] = "\(existing),\(cleanedValue)"
                } else {
                    result[key] = cleanedValue
                }
            } else {
                let key = canonicalKeyByLower[lower] ?? name
                canonicalKeyByLower[lower] = key
                result[key] = cleanedValue
            }
        }

        return result
    }

    var normalizedAWSRegion: String {
        let trimmed = awsRegion.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "us-east-1" : trimmed
    }

    var activeWireFormat: LCAgentWireFormat {
        switch activeProvider {
        case .custom:
            return customWireFormat
        case .awsBedrock:
            return .awsBedrockConverse
        case .openAI:
            return (openAIUseResponsesAPI || Self.isOpenAIResponsesOnlyModel(selectedModelID))
                ? .openAIResponses
                : .openAIChat
        case .azureOpenAI:
            return (azureUseResponsesAPI || Self.isOpenAIResponsesOnlyModel(selectedModelID))
                ? .openAIResponses
                : .openAIChat
        default:
            return activeProvider.defaultWireFormat
        }
    }

    var resolvedBaseURL: String {
        switch activeProvider {
        case .custom:
            return customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        case .awsBedrock:
            return "https://bedrock-runtime.\(normalizedAWSRegion).amazonaws.com"
        case .azureOpenAI:
            return azureEndpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        default:
            return activeProvider.defaultBaseURL
        }
    }

    /// Namespace for per-profile models and extra headers. Built-in profiles
    /// fall back to the legacy kind key when no profile has been selected yet.
    var profileKey: String { activeProfileID ?? activeProvider.rawValue }

    var keychainAPIKeyAccount: String {
        if let id = activeProfileID, !id.hasPrefix("builtin.") {
            return "apikey.profile.\(id)"
        }
        return "apikey.\(activeProvider.rawValue)"
    }

    var keychainOAuthAccount: String {
        if let id = activeProfileID, !id.hasPrefix("builtin.") {
            return "oauth.profile.\(id)"
        }
        return activeProvider == .custom ? "custom" : "oauth.profile.builtin.\(activeProvider.rawValue)"
    }

    var displayName: String {
        let label = activeProfileLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty { return label }
        return activeProvider == .custom && !customProviderLabel.isEmpty
            ? customProviderLabel : activeProvider.displayName
    }

    var modelCatalogCacheKey: String {
        "\(profileKey)|\(activeProvider.rawValue)|\(resolvedBaseURL.lowercased())|\(activeWireFormat.rawValue)"
    }

    var effectiveAuthMode: LCAgentAuthMode {
        switch activeProvider {
        case .anthropic:
            return .xAPIKey
        case .openAI, .deepSeek, .openRouter, .xAI, .groq, .mistral:
            return .bearer
        case .gemini:
            return .customHeader
        case .awsBedrock:
            return awsAuthMode
        case .azureOpenAI:
            return azureAuthMode
        case .appleFoundationModels:
            return .none
        case .custom:
            return customAuthMode
        }
    }

    func resolvedAuthHeaderName() -> String {
        switch activeProvider {
        case .gemini:
            return "x-goog-api-key"
        case .anthropic:
            return "x-api-key"
        case .azureOpenAI:
            return azureAuthMode == .bearer ? "Authorization" : "api-key"
        case .awsBedrock:
            return "Authorization"
        case .custom:
            if customAuthMode == .customHeader {
                return LCAgentKeychain.sanitizeHeaderName(customAuthHeaderName, fallback: "X-API-Key")
            }
            return customAuthMode == .xAPIKey ? "x-api-key" : "Authorization"
        case .openAI, .deepSeek, .openRouter, .xAI, .groq, .mistral, .appleFoundationModels:
            return "Authorization"
        }
    }
}
