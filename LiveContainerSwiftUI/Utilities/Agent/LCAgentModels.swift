//
//  LCAgentModels.swift
//  LiveContainerSwiftUI
//
//  Sendable, Codable core models for LiveContainer's on-device AI Agent,
//  Studio workspace sections, provider configurations, streaming events, and JSON schema values.
//

import Foundation

// MARK: - Studio & Builder Navigation

enum LCBuilderTab: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case projects, editor, console, sdks, settings
    var id: String { rawValue }
}

enum LCLinuxTab: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case terminal, browser, files, systems, settings
    var id: String { rawValue }
}

enum LCStudioSection: String, CaseIterable, Identifiable, Codable, Sendable {
    case agent
    case dumps

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .agent:
            return "Agent"
        case .dumps:
            return "Dumps"
        }
    }

    var systemImage: String {
        switch self {
        case .agent:
            return "sparkles"
        case .dumps:
            return "cpu"
        }
    }
}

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

enum LCAgentErrorKind: String, Codable, Equatable, Sendable {
    case auth
    case invalidURL
    case modelNotFound
    case rateLimited
    case contextFull
    case network
    case serverError
    case cancelled
    case other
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

struct LCAgentModelCatalogResult: Equatable, Sendable {
    let models: [LCAgentModelOption]
    let isFallback: Bool
    let fetchError: String?
    let fetchedAt: Date

    init(
        models: [LCAgentModelOption],
        isFallback: Bool,
        fetchError: String? = nil,
        fetchedAt: Date = Date()
    ) {
        self.models = models
        self.isFallback = isFallback
        self.fetchError = fetchError
        self.fetchedAt = fetchedAt
    }
}

struct LCAgentConnectionTestResult: Equatable, Sendable {
    let message: String
    let fetchedModels: [LCAgentModelOption]
    let probeUsedFallback: Bool
    let latencyMs: Int

    init(
        message: String,
        fetchedModels: [LCAgentModelOption] = [],
        probeUsedFallback: Bool = false,
        latencyMs: Int = 0
    ) {
        self.message = message
        self.fetchedModels = fetchedModels
        self.probeUsedFallback = probeUsedFallback
        self.latencyMs = latencyMs
    }
}

struct LCAgentImageAttachment: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let dataBase64: String
    let mimeType: String
    let caption: String?

    init(
        id: UUID = UUID(),
        dataBase64: String,
        mimeType: String = "image/jpeg",
        caption: String? = nil
    ) {
        self.id = id
        self.dataBase64 = dataBase64
        self.mimeType = mimeType
        self.caption = caption
    }
}

struct LCAgentQueuedSteer: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let text: String
    let createdAt: Date
    let imageAttachments: [LCAgentImageAttachment]

    init(
        id: UUID = UUID(),
        text: String,
        createdAt: Date = Date(),
        imageAttachments: [LCAgentImageAttachment] = []
    ) {
        self.id = id
        self.text = text
        self.createdAt = createdAt
        self.imageAttachments = imageAttachments
    }

    enum CodingKeys: String, CodingKey {
        case id
        case text
        case createdAt
        case imageAttachments
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.text = try container.decode(String.self, forKey: .text)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.imageAttachments = try container.decodeIfPresent([LCAgentImageAttachment].self, forKey: .imageAttachments) ?? []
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

enum LCAgentProviderKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case anthropic
    case openAI
    case gemini
    case awsBedrock
    case azureOpenAI
    case xAI
    case groq
    case mistral
    case deepSeek
    case openRouter
    case custom
    case appleFoundationModels

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .anthropic:
            return "Anthropic"
        case .openAI:
            return "OpenAI"
        case .gemini:
            return "Google Gemini"
        case .awsBedrock:
            return "AWS Bedrock"
        case .azureOpenAI:
            return "Azure OpenAI"
        case .xAI:
            return "xAI (Grok)"
        case .groq:
            return "Groq"
        case .mistral:
            return "Mistral"
        case .deepSeek:
            return "DeepSeek"
        case .openRouter:
            return "OpenRouter"
        case .custom:
            return "Custom / Local"
        case .appleFoundationModels:
            return "Apple On-Device"
        }
    }

    var systemImage: String {
        switch self {
        case .anthropic:
            return "brain.head.profile"
        case .openAI:
            return "sparkles"
        case .gemini:
            return "wand.and.stars"
        case .awsBedrock:
            return "cloud"
        case .azureOpenAI:
            return "cloud.fill"
        case .xAI:
            return "bolt.circle"
        case .groq:
            return "gauge.with.dots.needle.67percent"
        case .mistral:
            return "wind"
        case .deepSeek:
            return "magnifyingglass.circle"
        case .openRouter:
            return "arrow.triangle.branch"
        case .custom:
            return "server.rack"
        case .appleFoundationModels:
            return "apple.intelligence"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .anthropic:
            return "https://api.anthropic.com"
        case .openAI:
            return "https://api.openai.com/v1"
        case .gemini:
            return "https://generativelanguage.googleapis.com"
        case .awsBedrock:
            return "https://bedrock-runtime.us-east-1.amazonaws.com"
        case .azureOpenAI:
            return ""
        case .xAI:
            return "https://api.x.ai/v1"
        case .groq:
            return "https://api.groq.com/openai/v1"
        case .mistral:
            return "https://api.mistral.ai/v1"
        case .deepSeek:
            return "https://api.deepseek.com/v1"
        case .openRouter:
            return "https://openrouter.ai/api/v1"
        case .custom:
            return "http://127.0.0.1:11434/v1"
        case .appleFoundationModels:
            return ""
        }
    }

    var defaultWireFormat: LCAgentWireFormat {
        switch self {
        case .anthropic:
            return .claudeMessages
        case .openAI, .azureOpenAI, .xAI, .groq, .mistral, .deepSeek, .openRouter, .custom:
            return .openAIChat
        case .gemini:
            return .geminiNative
        case .awsBedrock:
            return .awsBedrockConverse
        case .appleFoundationModels:
            return .appleOnDevice
        }
    }

    var requiresAPIKey: Bool {
        switch self {
        case .anthropic, .openAI, .gemini, .awsBedrock, .azureOpenAI, .xAI, .groq, .mistral, .deepSeek, .openRouter:
            return true
        case .custom, .appleFoundationModels:
            return false
        }
    }

    var defaultModelID: String {
        switch self {
        case .anthropic:
            return "claude-sonnet-4-6"
        case .openAI:
            return "gpt-4.1"
        case .gemini:
            return "gemini-2.5-pro"
        case .awsBedrock:
            return "us.anthropic.claude-sonnet-4-6-v1:0"
        case .azureOpenAI:
            return "gpt-4.1"
        case .xAI:
            return "grok-4"
        case .groq:
            return "llama-3.3-70b-versatile"
        case .mistral:
            return "mistral-large-latest"
        case .deepSeek:
            return "deepseek-chat"
        case .openRouter:
            return "anthropic/claude-sonnet-4.6"
        case .custom:
            return "llama3.2"
        case .appleFoundationModels:
            return "apple-foundation-default"
        }
    }

    var fallbackModels: [LCAgentModelOption] {
        switch self {
        case .anthropic:
            return [
                LCAgentModelOption(
                    id: "claude-sonnet-4-6",
                    displayName: "Claude Sonnet 4.6",
                    provider: .anthropic,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 64_000
                ),
                LCAgentModelOption(
                    id: "claude-opus-4-6",
                    displayName: "Claude Opus 4.6",
                    provider: .anthropic,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 64_000
                ),
                LCAgentModelOption(
                    id: "claude-haiku-4-5-20251001",
                    displayName: "Claude Haiku 4.5",
                    provider: .anthropic,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 64_000
                )
            ]
        case .openAI:
            return [
                LCAgentModelOption(
                    id: "gpt-4.1",
                    displayName: "GPT-4.1",
                    provider: .openAI,
                    contextWindow: 1_000_000,
                    supportsThinking: false,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 32_768
                ),
                LCAgentModelOption(
                    id: "gpt-4.1-mini",
                    displayName: "GPT-4.1 Mini",
                    provider: .openAI,
                    contextWindow: 1_000_000,
                    supportsThinking: false,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 32_768
                ),
                LCAgentModelOption(
                    id: "gpt-5",
                    displayName: "GPT-5",
                    provider: .openAI,
                    contextWindow: 400_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 128_000
                ),
                LCAgentModelOption(
                    id: "gpt-5-mini",
                    displayName: "GPT-5 Mini",
                    provider: .openAI,
                    contextWindow: 400_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 128_000
                ),
                LCAgentModelOption(
                    id: "o4-mini",
                    displayName: "o4-mini",
                    provider: .openAI,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 100_000
                ),
                LCAgentModelOption(
                    id: "o3",
                    displayName: "o3",
                    provider: .openAI,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 100_000
                )
            ]
        case .gemini:
            return [
                LCAgentModelOption(
                    id: "gemini-2.5-pro",
                    displayName: "Gemini 2.5 Pro",
                    provider: .gemini,
                    contextWindow: 1_048_576,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsAudio: true,
                    supportsVideo: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 65_536
                ),
                LCAgentModelOption(
                    id: "gemini-2.5-flash",
                    displayName: "Gemini 2.5 Flash",
                    provider: .gemini,
                    contextWindow: 1_048_576,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsAudio: true,
                    supportsVideo: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 65_536
                ),
                LCAgentModelOption(
                    id: "gemini-2.5-flash-image",
                    displayName: "Gemini 2.5 Flash Image",
                    provider: .gemini,
                    contextWindow: 32_768,
                    supportsThinking: false,
                    supportsVision: true,
                    supportsImageGeneration: true,
                    supportsTools: false,
                    maxOutputTokens: 8_192
                )
            ]
        case .awsBedrock:
            return [
                LCAgentModelOption(
                    id: "us.anthropic.claude-sonnet-4-6-v1:0",
                    displayName: "Claude Sonnet 4.6 (Bedrock)",
                    provider: .awsBedrock,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true
                ),
                LCAgentModelOption(
                    id: "us.anthropic.claude-opus-4-6-v1:0",
                    displayName: "Claude Opus 4.6 (Bedrock)",
                    provider: .awsBedrock,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true
                ),
                LCAgentModelOption(
                    id: "us.amazon.nova-pro-v1:0",
                    displayName: "Amazon Nova Pro",
                    provider: .awsBedrock,
                    contextWindow: 300_000,
                    supportsThinking: false,
                    supportsVision: true,
                    supportsVideo: true,
                    supportsDocuments: true,
                    supportsTools: true
                ),
                LCAgentModelOption(
                    id: "us.meta.llama3-3-70b-instruct-v1:0",
                    displayName: "Llama 3.3 70B Instruct",
                    provider: .awsBedrock,
                    contextWindow: 128_000,
                    supportsThinking: false,
                    supportsVision: false,
                    supportsTools: true
                )
            ]
        case .azureOpenAI:
            return [
                LCAgentModelOption(
                    id: "gpt-4.1",
                    displayName: "GPT-4.1",
                    provider: .azureOpenAI,
                    contextWindow: 1_000_000,
                    supportsThinking: false,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 32_768
                ),
                LCAgentModelOption(
                    id: "gpt-5",
                    displayName: "GPT-5",
                    provider: .azureOpenAI,
                    contextWindow: 400_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 128_000
                ),
                LCAgentModelOption(
                    id: "o4-mini",
                    displayName: "o4-mini",
                    provider: .azureOpenAI,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 100_000
                )
            ]
        case .xAI:
            return [
                LCAgentModelOption(
                    id: "grok-4",
                    displayName: "Grok 4",
                    provider: .xAI,
                    contextWindow: 256_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true
                ),
                LCAgentModelOption(
                    id: "grok-3",
                    displayName: "Grok 3",
                    provider: .xAI,
                    contextWindow: 131_072,
                    supportsThinking: false,
                    supportsVision: false,
                    supportsTools: true
                )
            ]
        case .groq:
            return [
                LCAgentModelOption(
                    id: "llama-3.3-70b-versatile",
                    displayName: "Llama 3.3 70B Versatile",
                    provider: .groq,
                    contextWindow: 128_000,
                    supportsThinking: false,
                    supportsVision: false,
                    supportsTools: true
                ),
                LCAgentModelOption(
                    id: "openai/gpt-oss-120b",
                    displayName: "GPT-OSS 120B",
                    provider: .groq,
                    contextWindow: 128_000,
                    supportsThinking: true,
                    supportsVision: false,
                    supportsTools: true
                )
            ]
        case .mistral:
            return [
                LCAgentModelOption(
                    id: "mistral-large-latest",
                    displayName: "Mistral Large",
                    provider: .mistral,
                    contextWindow: 128_000,
                    supportsThinking: false,
                    supportsVision: false,
                    supportsTools: true
                ),
                LCAgentModelOption(
                    id: "codestral-latest",
                    displayName: "Codestral",
                    provider: .mistral,
                    contextWindow: 256_000,
                    supportsThinking: false,
                    supportsVision: false,
                    supportsTools: true
                )
            ]
        case .deepSeek:
            return [
                LCAgentModelOption(
                    id: "deepseek-chat",
                    displayName: "DeepSeek Chat (V3)",
                    provider: .deepSeek,
                    contextWindow: 128_000,
                    supportsThinking: false,
                    supportsVision: false,
                    supportsTools: true
                ),
                LCAgentModelOption(
                    id: "deepseek-reasoner",
                    displayName: "DeepSeek Reasoner (R1)",
                    provider: .deepSeek,
                    contextWindow: 128_000,
                    supportsThinking: true,
                    supportsVision: false,
                    supportsTools: true
                )
            ]
        case .openRouter:
            return [
                LCAgentModelOption(
                    id: "anthropic/claude-sonnet-4.6",
                    displayName: "Claude Sonnet 4.6 (OpenRouter)",
                    provider: .openRouter,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 64_000
                ),
                LCAgentModelOption(
                    id: "openai/gpt-4.1",
                    displayName: "GPT-4.1 (OpenRouter)",
                    provider: .openRouter,
                    contextWindow: 1_000_000,
                    supportsThinking: false,
                    supportsVision: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 32_768
                ),
                LCAgentModelOption(
                    id: "google/gemini-2.5-pro",
                    displayName: "Gemini 2.5 Pro (OpenRouter)",
                    provider: .openRouter,
                    contextWindow: 1_048_576,
                    supportsThinking: true,
                    supportsVision: true,
                    supportsAudio: true,
                    supportsVideo: true,
                    supportsDocuments: true,
                    supportsTools: true,
                    maxOutputTokens: 65_536
                ),
                LCAgentModelOption(
                    id: "google/gemini-2.5-flash-image",
                    displayName: "Gemini 2.5 Flash Image (OpenRouter)",
                    provider: .openRouter,
                    contextWindow: 32_768,
                    supportsThinking: false,
                    supportsVision: true,
                    supportsImageGeneration: true,
                    supportsTools: false,
                    maxOutputTokens: 8_192
                )
            ]
        case .custom:
            return [
                LCAgentModelOption(
                    id: "llama3.2",
                    displayName: "Llama 3.2 (Local)",
                    provider: .custom,
                    contextWindow: 128_000,
                    supportsThinking: false,
                    supportsVision: false,
                    supportsTools: true
                ),
                LCAgentModelOption(
                    id: "qwen2.5-coder:14b",
                    displayName: "Qwen 2.5 Coder 14B",
                    provider: .custom,
                    contextWindow: 128_000,
                    supportsThinking: false,
                    supportsVision: false,
                    supportsTools: true
                )
            ]
        case .appleFoundationModels:
            return [
                LCAgentModelOption(
                    id: "apple-foundation-default",
                    displayName: "Apple Intelligence (On-Device)",
                    provider: .appleFoundationModels,
                    contextWindow: 4_096,
                    supportsThinking: false,
                    supportsVision: false,
                    supportsTools: false
                )
            ]
        }
    }
}

struct LCAgentModelOption: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let displayName: String
    let provider: LCAgentProviderKind
    let contextWindow: Int
    let supportsThinking: Bool
    let supportsVision: Bool
    let supportsText: Bool
    let supportsAudio: Bool
    let supportsVideo: Bool
    let supportsDocuments: Bool
    let supportsImageGeneration: Bool
    let supportsTools: Bool
    let maxOutputTokens: Int?

    init(
        id: String,
        displayName: String,
        provider: LCAgentProviderKind,
        contextWindow: Int = 128_000,
        supportsThinking: Bool = false,
        supportsVision: Bool = false,
        supportsText: Bool = true,
        supportsAudio: Bool = false,
        supportsVideo: Bool = false,
        supportsDocuments: Bool = false,
        supportsImageGeneration: Bool = false,
        supportsTools: Bool = true,
        maxOutputTokens: Int? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.provider = provider
        self.contextWindow = contextWindow
        self.supportsThinking = supportsThinking
        self.supportsVision = supportsVision
        self.supportsText = supportsText
        self.supportsAudio = supportsAudio
        self.supportsVideo = supportsVideo
        self.supportsDocuments = supportsDocuments
        self.supportsImageGeneration = supportsImageGeneration
        self.supportsTools = supportsTools
        self.maxOutputTokens = maxOutputTokens
    }

    enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case provider
        case contextWindow
        case supportsThinking
        case supportsVision
        case supportsText
        case supportsAudio
        case supportsVideo
        case supportsDocuments
        case supportsImageGeneration
        case supportsTools
        case maxOutputTokens
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.displayName = try container.decode(String.self, forKey: .displayName)
        self.provider = try container.decode(LCAgentProviderKind.self, forKey: .provider)
        self.contextWindow = try container.decodeIfPresent(Int.self, forKey: .contextWindow) ?? 128_000
        self.supportsThinking = try container.decodeIfPresent(Bool.self, forKey: .supportsThinking) ?? false
        self.supportsVision = try container.decodeIfPresent(Bool.self, forKey: .supportsVision) ?? false
        self.supportsText = try container.decodeIfPresent(Bool.self, forKey: .supportsText) ?? true
        self.supportsAudio = try container.decodeIfPresent(Bool.self, forKey: .supportsAudio) ?? false
        self.supportsVideo = try container.decodeIfPresent(Bool.self, forKey: .supportsVideo) ?? false
        self.supportsDocuments = try container.decodeIfPresent(Bool.self, forKey: .supportsDocuments) ?? false
        self.supportsImageGeneration = try container.decodeIfPresent(Bool.self, forKey: .supportsImageGeneration) ?? false
        self.supportsTools = try container.decodeIfPresent(Bool.self, forKey: .supportsTools) ?? true
        self.maxOutputTokens = try container.decodeIfPresent(Int.self, forKey: .maxOutputTokens)
    }

    var isTextOnly: Bool {
        !supportsVision && !supportsAudio && !supportsVideo && !supportsImageGeneration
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

    init(
        activeProvider: LCAgentProviderKind = .anthropic,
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
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.activeProvider = try container.decodeIfPresent(LCAgentProviderKind.self, forKey: .activeProvider) ?? .anthropic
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
            if let explicit = selectedModelByProvider[activeProvider.rawValue]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicit.isEmpty {
                return explicit
            }
            return activeProvider.defaultModelID
        }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                selectedModelByProvider.removeValue(forKey: activeProvider.rawValue)
            } else {
                selectedModelByProvider[activeProvider.rawValue] = trimmed
            }
        }
    }

    var activeExtraHeaders: [LCAgentExtraHeader] {
        get {
            extraHeadersByProvider[activeProvider.rawValue] ?? []
        }
        set {
            if newValue.isEmpty {
                extraHeadersByProvider.removeValue(forKey: activeProvider.rawValue)
            } else {
                extraHeadersByProvider[activeProvider.rawValue] = newValue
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

    var modelCatalogCacheKey: String {
        "\(activeProvider.rawValue)|\(resolvedBaseURL.lowercased())|\(activeWireFormat.rawValue)"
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

// MARK: - Local Voice / Text Commands

enum LCAgentLocalCommand: Equatable, Sendable {
    case stop

    private static let fillerWords: Set<String> = ["please", "ok", "okay", "now", "just", "um", "uh"]

    init?(utterance: String) {
        let normalized = Self.normalize(utterance)
        switch normalized {
        case "stop", "stop it", "cancel", "cancel it", "cancel that", "never mind", "nevermind":
            self = .stop
        default:
            return nil
        }
    }

    static func normalize(_ utterance: String) -> String {
        var words: [String] = []
        let cleaned = utterance.lowercased()
            .replacingOccurrences(of: "'", with: "")
            .replacingOccurrences(of: "\u{2019}", with: "")
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        for raw in cleaned {
            let word = String(raw)
            if !fillerWords.contains(word) && word != words.last {
                words.append(word)
            }
        }
        return words.joined(separator: " ")
    }
}

// MARK: - Conversation Messages & Content Blocks

struct LCAgentToolCall: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    let inputJSON: String
    let thoughtSignature: String?

    init(
        id: String,
        name: String,
        inputJSON: String,
        thoughtSignature: String? = nil
    ) {
        self.id = id
        self.name = name
        self.inputJSON = inputJSON
        self.thoughtSignature = thoughtSignature
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case inputJSON
        case thoughtSignature
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.inputJSON = try container.decode(String.self, forKey: .inputJSON)
        self.thoughtSignature = try container.decodeIfPresent(String.self, forKey: .thoughtSignature)
    }

    func decodedArguments() -> [String: LCJSONValue]? {
        guard let data = inputJSON.data(using: .utf8),
              let value = try? JSONDecoder().decode(LCJSONValue.self, from: data),
              case .object(let dict) = value else {
            return nil
        }
        return dict
    }
}

struct LCAgentToolResultPayload: Identifiable, Codable, Equatable, Sendable {
    var id: String { toolUseId }
    let toolUseId: String
    let name: String
    let content: String
    let isError: Bool
    let imageBase64: String?

    init(
        toolUseId: String,
        name: String,
        content: String,
        isError: Bool = false,
        imageBase64: String? = nil
    ) {
        self.toolUseId = toolUseId
        self.name = name
        self.content = content
        self.isError = isError
        self.imageBase64 = imageBase64
    }
}

enum LCAgentContentBlock: Codable, Equatable, Sendable {
    case text(String)
    case thinking(String)
    case toolUse(LCAgentToolCall)
    case toolResult(LCAgentToolResultPayload)
    case image(dataBase64: String, mimeType: String, caption: String?)
    case providerReasoning(provider: String, text: String?, signature: String?, opaqueData: String?)

    var displayThinkingText: String? {
        switch self {
        case .thinking(let text):
            return text
        case .providerReasoning(_, let text, _, _):
            return text
        case .text, .toolUse, .toolResult, .image:
            return nil
        }
    }
}

enum LCAgentMessageRole: String, Codable, Sendable {
    case user
    case assistant
    case tool
}

struct LCAgentTokenUsage: Codable, Equatable, Sendable {
    var inputTokens: Int = 0
    var outputTokens: Int = 0
    var cachedTokens: Int = 0
    var cacheReadTokens: Int = 0
    var cacheWriteTokens: Int = 0
    var reasoningTokens: Int = 0
    var costUSD: Double? = nil

    init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cachedTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        reasoningTokens: Int = 0,
        costUSD: Double? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.costUSD = costUSD
    }

    enum CodingKeys: String, CodingKey {
        case inputTokens
        case outputTokens
        case cachedTokens
        case cacheReadTokens
        case cacheWriteTokens
        case reasoningTokens
        case costUSD
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.inputTokens = try container.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0
        self.outputTokens = try container.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0
        self.cachedTokens = try container.decodeIfPresent(Int.self, forKey: .cachedTokens) ?? 0
        self.cacheReadTokens = try container.decodeIfPresent(Int.self, forKey: .cacheReadTokens) ?? 0
        self.cacheWriteTokens = try container.decodeIfPresent(Int.self, forKey: .cacheWriteTokens) ?? 0
        self.reasoningTokens = try container.decodeIfPresent(Int.self, forKey: .reasoningTokens) ?? 0
        self.costUSD = try container.decodeIfPresent(Double.self, forKey: .costUSD)
    }

    var totalTokens: Int {
        inputTokens + outputTokens
    }
}

struct LCAgentMessage: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let role: LCAgentMessageRole
    let blocks: [LCAgentContentBlock]
    let createdAt: Date
    let usage: LCAgentTokenUsage?
    let attachedContextLabels: [String]?
    let modelID: String?
    let provider: LCAgentProviderKind?
    var wasEdited: Bool

    init(
        id: UUID = UUID(),
        role: LCAgentMessageRole,
        blocks: [LCAgentContentBlock],
        createdAt: Date = Date(),
        usage: LCAgentTokenUsage? = nil,
        attachedContextLabels: [String]? = nil,
        modelID: String? = nil,
        provider: LCAgentProviderKind? = nil,
        wasEdited: Bool = false
    ) {
        self.id = id
        self.role = role
        self.blocks = blocks
        self.createdAt = createdAt
        self.usage = usage
        self.attachedContextLabels = attachedContextLabels
        self.modelID = modelID
        self.provider = provider
        self.wasEdited = wasEdited
    }

    enum CodingKeys: String, CodingKey {
        case id
        case role
        case blocks
        case createdAt
        case usage
        case attachedContextLabels
        case modelID
        case provider
        case wasEdited
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.role = try container.decode(LCAgentMessageRole.self, forKey: .role)
        self.blocks = try container.decode([LCAgentContentBlock].self, forKey: .blocks)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.usage = try container.decodeIfPresent(LCAgentTokenUsage.self, forKey: .usage)
        self.attachedContextLabels = try container.decodeIfPresent([String].self, forKey: .attachedContextLabels)
        self.modelID = try container.decodeIfPresent(String.self, forKey: .modelID)
        self.provider = try container.decodeIfPresent(LCAgentProviderKind.self, forKey: .provider)
        self.wasEdited = try container.decodeIfPresent(Bool.self, forKey: .wasEdited) ?? false
    }

    var plainText: String {
        blocks.compactMap { block in
            if case .text(let text) = block {
                return text
            }
            return nil
        }.joined(separator: "\n")
    }

    /// Clean user-facing message text with any legacy or injected `<attached_context>...</attached_context>` blocks stripped.
    var displayText: String {
        let raw = plainText
        guard raw.contains("<attached_context>") else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var cleaned = raw
        while let startRange = cleaned.range(of: "<attached_context>") {
            if let endRange = cleaned.range(of: "</attached_context>", range: startRange.upperBound..<cleaned.endIndex) {
                cleaned.removeSubrange(startRange.lowerBound..<endRange.upperBound)
            } else {
                cleaned.removeSubrange(startRange.lowerBound..<cleaned.endIndex)
                break
            }
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var imageBlocks: [(dataBase64: String, mimeType: String, caption: String?)] {
        blocks.compactMap { block in
            if case .image(let dataBase64, let mimeType, let caption) = block {
                return (dataBase64: dataBase64, mimeType: mimeType, caption: caption)
            }
            return nil
        }
    }
}

// MARK: - Live Previews, Changes, Checkpoints, Questions, Reviews

struct LCAgentLiveWritePreview: Equatable, Sendable {
    let toolName: String
    let filePath: String
    let lineCount: Int
    let byteCount: Int
    let tailLines: String

    init(
        toolName: String,
        filePath: String,
        lineCount: Int,
        byteCount: Int,
        tailLines: String
    ) {
        self.toolName = toolName
        self.filePath = filePath
        self.lineCount = lineCount
        self.byteCount = byteCount
        self.tailLines = tailLines
    }
}

struct LCAgentFileChangeSummary: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let filePath: String
    let addedLines: Int
    let removedLines: Int
    let diffPreview: String
    let timestamp: Date
    let turnUserMessageID: UUID?
    let checkpointID: UUID?

    init(
        id: UUID = UUID(),
        filePath: String,
        addedLines: Int,
        removedLines: Int,
        diffPreview: String,
        timestamp: Date = Date(),
        turnUserMessageID: UUID? = nil,
        checkpointID: UUID? = nil
    ) {
        self.id = id
        self.filePath = filePath
        self.addedLines = addedLines
        self.removedLines = removedLines
        self.diffPreview = diffPreview
        self.timestamp = timestamp
        self.turnUserMessageID = turnUserMessageID
        self.checkpointID = checkpointID
    }

    enum CodingKeys: String, CodingKey {
        case id
        case filePath
        case addedLines
        case removedLines
        case diffPreview
        case timestamp
        case turnUserMessageID
        case checkpointID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.filePath = try container.decode(String.self, forKey: .filePath)
        self.addedLines = try container.decode(Int.self, forKey: .addedLines)
        self.removedLines = try container.decode(Int.self, forKey: .removedLines)
        self.diffPreview = try container.decode(String.self, forKey: .diffPreview)
        self.timestamp = try container.decode(Date.self, forKey: .timestamp)
        self.turnUserMessageID = try container.decodeIfPresent(UUID.self, forKey: .turnUserMessageID)
        self.checkpointID = try container.decodeIfPresent(UUID.self, forKey: .checkpointID)
    }
}

struct LCAgentCheckpoint: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let label: String
    let projectId: String
    let createdAt: Date
    let snapshotFolderName: String
    let fileCount: Int

    init(
        id: UUID = UUID(),
        label: String,
        projectId: String,
        createdAt: Date = Date(),
        snapshotFolderName: String,
        fileCount: Int
    ) {
        self.id = id
        self.label = label
        self.projectId = projectId
        self.createdAt = createdAt
        self.snapshotFolderName = snapshotFolderName
        self.fileCount = fileCount
    }
}

struct LCAgentQuestion: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let prompt: String
    let options: [String]
    let allowFreeText: Bool

    init(
        id: String = UUID().uuidString,
        prompt: String,
        options: [String] = [],
        allowFreeText: Bool = true
    ) {
        self.id = id
        self.prompt = prompt
        self.options = options
        self.allowFreeText = allowFreeText
    }
}

struct LCAgentReviewFinding: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let severity: String
    let file: String
    let line: Int?
    let title: String
    let detail: String
    var isSelected: Bool

    init(
        id: UUID = UUID(),
        severity: String,
        file: String,
        line: Int? = nil,
        title: String,
        detail: String,
        isSelected: Bool = true
    ) {
        self.id = id
        self.severity = severity
        self.file = file
        self.line = line
        self.title = title
        self.detail = detail
        self.isSelected = isSelected
    }
}

// MARK: - Studio Projects & Agent Sessions

struct LCStudioProjectInfo: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var name: String
    var bundleIdentifier: String
    var sdkVersion: String
    var minimumIOSVersion: String
    let createdAt: Date
    var updatedAt: Date

    init(
        id: String,
        name: String,
        bundleIdentifier: String,
        sdkVersion: String = "27.2",
        minimumIOSVersion: String = "17.0",
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.sdkVersion = sdkVersion
        self.minimumIOSVersion = minimumIOSVersion
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

struct LCAgentSessionSummary: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var title: String
    var projectId: String?
    var updatedAt: Date
    var messageCount: Int
    var totalInputTokens: Int
    var totalOutputTokens: Int

    init(
        id: UUID,
        title: String,
        projectId: String? = nil,
        updatedAt: Date = Date(),
        messageCount: Int = 0,
        totalInputTokens: Int = 0,
        totalOutputTokens: Int = 0
    ) {
        self.id = id
        self.title = title
        self.projectId = projectId
        self.updatedAt = updatedAt
        self.messageCount = messageCount
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
    }
}

struct LCAgentTurnVariant: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var messages: [LCAgentMessage]
    var fileChanges: [LCAgentFileChangeSummary]
    var trailingMessages: [LCAgentMessage]?
    var modelID: String?
    var provider: LCAgentProviderKind?
    let createdAt: Date

    init(
        id: UUID = UUID(),
        messages: [LCAgentMessage],
        fileChanges: [LCAgentFileChangeSummary] = [],
        trailingMessages: [LCAgentMessage]? = nil,
        modelID: String? = nil,
        provider: LCAgentProviderKind? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.messages = messages
        self.fileChanges = fileChanges
        self.trailingMessages = trailingMessages
        self.modelID = modelID
        self.provider = provider
        self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey {
        case id
        case messages
        case fileChanges
        case trailingMessages
        case modelID
        case provider
        case createdAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.messages = try container.decodeIfPresent([LCAgentMessage].self, forKey: .messages) ?? []
        self.fileChanges = try container.decodeIfPresent([LCAgentFileChangeSummary].self, forKey: .fileChanges) ?? []
        self.trailingMessages = try container.decodeIfPresent([LCAgentMessage].self, forKey: .trailingMessages)
        self.modelID = try container.decodeIfPresent(String.self, forKey: .modelID)
        self.provider = try container.decodeIfPresent(LCAgentProviderKind.self, forKey: .provider)
        self.createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

struct LCAgentTurnVariantGroup: Codable, Equatable, Sendable {
    let anchorUserMessageID: UUID
    var variants: [LCAgentTurnVariant]
    var activeIndex: Int

    init(
        anchorUserMessageID: UUID,
        variants: [LCAgentTurnVariant],
        activeIndex: Int = 0
    ) {
        self.anchorUserMessageID = anchorUserMessageID
        self.variants = variants
        self.activeIndex = activeIndex
    }

    enum CodingKeys: String, CodingKey {
        case anchorUserMessageID
        case variants
        case activeIndex
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.anchorUserMessageID = try container.decode(UUID.self, forKey: .anchorUserMessageID)
        self.variants = try container.decodeIfPresent([LCAgentTurnVariant].self, forKey: .variants) ?? []
        self.activeIndex = try container.decodeIfPresent(Int.self, forKey: .activeIndex) ?? 0
    }
}

struct LCAgentSessionThread: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var title: String
    var projectId: String?
    let createdAt: Date
    var updatedAt: Date
    var messages: [LCAgentMessage]
    var fileChanges: [LCAgentFileChangeSummary]
    var totalInputTokens: Int
    var totalOutputTokens: Int
    var lastError: String?
    var wasInterrupted: Bool
    var loadedToolGroups: Set<LCAgentToolGroup>
    var turnVariantGroups: [UUID: LCAgentTurnVariantGroup] = [:]

    init(
        id: UUID = UUID(),
        title: String = "New Session",
        projectId: String? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        messages: [LCAgentMessage] = [],
        fileChanges: [LCAgentFileChangeSummary] = [],
        totalInputTokens: Int = 0,
        totalOutputTokens: Int = 0,
        lastError: String? = nil,
        wasInterrupted: Bool = false,
        loadedToolGroups: Set<LCAgentToolGroup> = [],
        turnVariantGroups: [UUID: LCAgentTurnVariantGroup] = [:]
    ) {
        self.id = id
        self.title = title
        self.projectId = projectId
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.messages = messages
        self.fileChanges = fileChanges
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
        self.lastError = lastError
        self.wasInterrupted = wasInterrupted
        self.loadedToolGroups = loadedToolGroups
        self.turnVariantGroups = turnVariantGroups
    }

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case projectId
        case createdAt
        case updatedAt
        case messages
        case fileChanges
        case totalInputTokens
        case totalOutputTokens
        case lastError
        case wasInterrupted
        case loadedToolGroups
        case turnVariantGroups
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.projectId = try container.decodeIfPresent(String.self, forKey: .projectId)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        self.messages = try container.decode([LCAgentMessage].self, forKey: .messages)
        self.fileChanges = try container.decodeIfPresent([LCAgentFileChangeSummary].self, forKey: .fileChanges) ?? []
        self.totalInputTokens = try container.decodeIfPresent(Int.self, forKey: .totalInputTokens) ?? 0
        self.totalOutputTokens = try container.decodeIfPresent(Int.self, forKey: .totalOutputTokens) ?? 0
        self.lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        self.wasInterrupted = try container.decodeIfPresent(Bool.self, forKey: .wasInterrupted) ?? false
        self.loadedToolGroups = try container.decodeIfPresent(Set<LCAgentToolGroup>.self, forKey: .loadedToolGroups) ?? []
        self.turnVariantGroups = try container.decodeIfPresent([UUID: LCAgentTurnVariantGroup].self, forKey: .turnVariantGroups) ?? [:]
    }

    var summary: LCAgentSessionSummary {
        LCAgentSessionSummary(
            id: id,
            title: title,
            projectId: projectId,
            updatedAt: updatedAt,
            messageCount: messages.count,
            totalInputTokens: totalInputTokens,
            totalOutputTokens: totalOutputTokens
        )
    }
}

struct LCAgentStatusSummary: Equatable, Sendable {
    let isRunning: Bool
    let phaseText: String
    let detailText: String
    let hasPendingQuestions: Bool
    let sessionTitle: String
    var liveResponseSnippet: String = ""
    var lastAssistantSnippet: String = ""

    init(
        isRunning: Bool,
        phaseText: String,
        detailText: String,
        hasPendingQuestions: Bool,
        sessionTitle: String,
        liveResponseSnippet: String = "",
        lastAssistantSnippet: String = ""
    ) {
        self.isRunning = isRunning
        self.phaseText = phaseText
        self.detailText = detailText
        self.hasPendingQuestions = hasPendingQuestions
        self.sessionTitle = sessionTitle
        self.liveResponseSnippet = liveResponseSnippet
        self.lastAssistantSnippet = lastAssistantSnippet
    }

    static let idle = LCAgentStatusSummary(
        isRunning: false,
        phaseText: "Idle",
        detailText: "",
        hasPendingQuestions: false,
        sessionTitle: "",
        liveResponseSnippet: "",
        lastAssistantSnippet: ""
    )
}

// MARK: - JSON Value & Tool Definitions

enum LCJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([LCJSONValue])
    case object([String: LCJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([LCJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: LCJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .bool(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        case .null:
            try container.encodeNil()
        }
    }

    func toFoundationObject() -> Any {
        switch self {
        case .string(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value
        case .bool(let value):
            return value
        case .array(let values):
            return values.map { $0.toFoundationObject() }
        case .object(let dict):
            return dict.mapValues { $0.toFoundationObject() }
        case .null:
            return NSNull()
        }
    }

    static func fromFoundationObject(_ object: Any) -> LCJSONValue {
        switch object {
        case is NSNull:
            return .null
        case let string as String:
            return .string(string)
        case let number as NSNumber:
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            if CFNumberIsFloatType(number) {
                return .double(number.doubleValue)
            }
            return .int(number.intValue)
        case let array as [Any]:
            return .array(array.map { fromFoundationObject($0) })
        case let dict as [String: Any]:
            return .object(dict.mapValues { fromFoundationObject($0) })
        default:
            return .string(String(describing: object))
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value):
            guard value.isFinite, value >= -9223372036854775808.0, value < 9223372036854775808.0 else {
                return nil
            }
            return Int(value)
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [LCJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: LCJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }
}

enum LCAgentToolExecutionMode: String, Codable, Equatable, Hashable, Sendable {
    case parallelReadOnly
    case serialMutating
    case interactive
}

enum LCAgentToolGroup: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case core
    case binaryRE = "binary_re"
    case debugRuntime = "debug_runtime"
    case appOpsContainers = "app_ops_containers"
    case studioIDE = "studio_ide"
    case linuxCLI = "linux_cli"
    case selfSigner = "self_signer"
}

struct LCAgentToolDefinition: Sendable {
    let name: String
    let description: String
    let inputSchema: [String: LCJSONValue]
    let executionMode: LCAgentToolExecutionMode
    let group: LCAgentToolGroup
    let deferLoading: Bool

    init(
        name: String,
        description: String,
        inputSchema: [String: LCJSONValue],
        executionMode: LCAgentToolExecutionMode = .serialMutating,
        group: LCAgentToolGroup = .core,
        deferLoading: Bool = false
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.executionMode = executionMode
        self.group = group
        self.deferLoading = deferLoading
    }
}

// MARK: - Streaming Events & Errors

enum LCAgentStreamEvent: Sendable {
    case textDelta(String)
    case thinkingDelta(String)
    case toolInputDelta(id: String, name: String, partialJSON: String)
    case retryStatus(attempt: Int, delaySeconds: Double, reason: String)
    case completedTurn(blocks: [LCAgentContentBlock], usage: LCAgentTokenUsage, stopReason: String)
}

enum LCAgentError: LocalizedError, Sendable {
    case missingAPIKey(LCAgentProviderKind)
    case invalidEndpointURL(String)
    case httpError(Int, String)
    case networkError(String)
    case cancelled
    case contextWindowExceeded
    case appleOnDeviceUnavailable(String)
    case oauthError(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "Missing API key for \(provider.displayName). Add your key in Agent Provider Settings."
        case .invalidEndpointURL(let detail):
            return "Invalid endpoint URL: \(detail)"
        case .httpError(let statusCode, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "Provider request failed with HTTP \(statusCode)."
            }
            return "HTTP \(statusCode): \(trimmed)"
        case .networkError(let message):
            return "Network error: \(message)"
        case .cancelled:
            return "Agent turn was cancelled."
        case .contextWindowExceeded:
            return "The conversation exceeded the model's context window. Start a new session or compact history."
        case .appleOnDeviceUnavailable(let reason):
            return "Apple On-Device model unavailable: \(reason)"
        case .oauthError(let message):
            return "OAuth authentication failed: \(message)"
        }
    }

    var errorKind: LCAgentErrorKind {
        switch self {
        case .missingAPIKey, .oauthError:
            return .auth
        case .invalidEndpointURL:
            return .invalidURL
        case .httpError(let statusCode, let message):
            switch statusCode {
            case 401, 403:
                return .auth
            case 404:
                return .modelNotFound
            case 429:
                return .rateLimited
            case 413:
                return .contextFull
            case 500...599:
                return .serverError
            default:
                return Self.classifyErrorKind(fromMessage: message)
            }
        case .networkError(let message):
            let inferred = Self.classifyErrorKind(fromMessage: message)
            return inferred == .other ? .network : inferred
        case .cancelled:
            return .cancelled
        case .contextWindowExceeded:
            return .contextFull
        case .appleOnDeviceUnavailable:
            return .other
        }
    }

    static func classifyErrorKind(from error: Error) -> LCAgentErrorKind {
        if let agentError = error as? LCAgentError {
            return agentError.errorKind
        }
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled {
                return .cancelled
            }
            if urlError.code == .badURL || urlError.code == .unsupportedURL {
                return .invalidURL
            }
            return .network
        }
        return classifyErrorKind(fromMessage: error.localizedDescription)
    }

    static func classifyErrorKind(fromMessage message: String) -> LCAgentErrorKind {
        let lower = message.lowercased()
        if lower.contains("cancel") {
            return .cancelled
        }
        if lower.contains("invalid endpoint")
            || lower.contains("invalid url")
            || lower.contains("malformed url")
            || lower.contains("unsupported scheme")
            || lower.contains("url must start with")
            || lower.contains("insecure http://") {
            return .invalidURL
        }
        if lower.contains("401")
            || lower.contains("403")
            || lower.contains("missing api key")
            || lower.contains("invalid api key")
            || lower.contains("incorrect api key")
            || lower.contains("unauthorized")
            || lower.contains("forbidden")
            || lower.contains("authentication")
            || lower.contains("oauth")
            || lower.contains("waf")
            || lower.contains("cloudflare")
            || lower.contains("access denied") {
            return .auth
        }
        if lower.contains("context window")
            || lower.contains("context_length_exceeded")
            || lower.contains("maximum context length")
            || lower.contains("too many tokens")
            || lower.contains("prompt is too long")
            || lower.contains("token count exceeds")
            || lower.contains("request too large") {
            return .contextFull
        }
        if lower.contains("429")
            || lower.contains("rate limit")
            || lower.contains("rate_limit")
            || lower.contains("too many requests")
            || lower.contains("quota exceeded") {
            return .rateLimited
        }
        if lower.contains("model not found")
            || lower.contains("model_not_found")
            || lower.contains("does not exist")
            || lower.contains("404") {
            return .modelNotFound
        }
        if lower.contains("500")
            || lower.contains("502")
            || lower.contains("503")
            || lower.contains("504")
            || lower.contains("529")
            || lower.contains("internal server error")
            || lower.contains("bad gateway")
            || lower.contains("service unavailable")
            || lower.contains("gateway timeout")
            || lower.contains("overloaded") {
            return .serverError
        }
        if lower.contains("network")
            || lower.contains("offline")
            || lower.contains("timed out")
            || lower.contains("timeout")
            || lower.contains("could not connect")
            || lower.contains("cannot connect")
            || lower.contains("connection refused")
            || lower.contains("connection lost")
            || lower.contains("dns")
            || lower.contains("host")
            || lower.contains("tls")
            || lower.contains("ssl")
            || lower.contains("not connected to the internet") {
            return .network
        }
        return .other
    }
}
