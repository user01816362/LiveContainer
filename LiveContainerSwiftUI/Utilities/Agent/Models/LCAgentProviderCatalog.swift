//
//  LCAgentProviderCatalog.swift
//  LiveContainerSwiftUI
//
//  Supported AI provider catalog, fallback model definitions, and model discovery results.
//

import Foundation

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
