//
//  LCAgentModels.swift
//  LiveContainerSwiftUI
//
//  Sendable, Codable core models for LiveContainer's on-device AI Agent,
//  Studio workspace sections, provider configurations, streaming events, and JSON schema values.
//

import Foundation

// MARK: - Studio Navigation

enum LCStudioSection: String, CaseIterable, Identifiable, Codable, Sendable {
    case agent
    case ide
    case dumps

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .agent:
            return "Agent"
        case .ide:
            return "IDE"
        case .dumps:
            return "Dumps"
        }
    }

    var systemImage: String {
        switch self {
        case .agent:
            return "sparkles"
        case .ide:
            return "chevron.left.forwardslash.chevron.right"
        case .dumps:
            return "cpu"
        }
    }
}

// MARK: - Providers & Wire Formats

enum LCAgentWireFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case openAIChat
    case claudeMessages
    case geminiNative
    case appleOnDevice

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAIChat:
            return "OpenAI Chat Completions"
        case .claudeMessages:
            return "Anthropic Messages"
        case .geminiNative:
            return "Google Gemini"
        case .appleOnDevice:
            return "Apple Foundation Models"
        }
    }
}

enum LCAgentProviderKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case anthropic
    case openAI
    case gemini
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
        case .openAI, .deepSeek, .openRouter, .custom:
            return .openAIChat
        case .gemini:
            return .geminiNative
        case .appleFoundationModels:
            return .appleOnDevice
        }
    }

    var requiresAPIKey: Bool {
        switch self {
        case .anthropic, .openAI, .gemini, .deepSeek, .openRouter:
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
                    supportsVision: true
                ),
                LCAgentModelOption(
                    id: "claude-opus-4-6",
                    displayName: "Claude Opus 4.6",
                    provider: .anthropic,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true
                ),
                LCAgentModelOption(
                    id: "claude-haiku-4-5-20251001",
                    displayName: "Claude Haiku 4.5",
                    provider: .anthropic,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true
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
                    supportsVision: true
                ),
                LCAgentModelOption(
                    id: "gpt-4.1-mini",
                    displayName: "GPT-4.1 Mini",
                    provider: .openAI,
                    contextWindow: 1_000_000,
                    supportsThinking: false,
                    supportsVision: true
                ),
                LCAgentModelOption(
                    id: "o4-mini",
                    displayName: "o4-mini",
                    provider: .openAI,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true
                ),
                LCAgentModelOption(
                    id: "o3",
                    displayName: "o3",
                    provider: .openAI,
                    contextWindow: 200_000,
                    supportsThinking: true,
                    supportsVision: true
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
                    supportsVision: true
                ),
                LCAgentModelOption(
                    id: "gemini-2.5-flash",
                    displayName: "Gemini 2.5 Flash",
                    provider: .gemini,
                    contextWindow: 1_048_576,
                    supportsThinking: true,
                    supportsVision: true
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
                    supportsVision: false
                ),
                LCAgentModelOption(
                    id: "deepseek-reasoner",
                    displayName: "DeepSeek Reasoner (R1)",
                    provider: .deepSeek,
                    contextWindow: 128_000,
                    supportsThinking: true,
                    supportsVision: false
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
                    supportsVision: true
                ),
                LCAgentModelOption(
                    id: "openai/gpt-4.1",
                    displayName: "GPT-4.1 (OpenRouter)",
                    provider: .openRouter,
                    contextWindow: 1_000_000,
                    supportsThinking: false,
                    supportsVision: true
                ),
                LCAgentModelOption(
                    id: "google/gemini-2.5-pro",
                    displayName: "Gemini 2.5 Pro (OpenRouter)",
                    provider: .openRouter,
                    contextWindow: 1_048_576,
                    supportsThinking: true,
                    supportsVision: true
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
                    supportsVision: false
                ),
                LCAgentModelOption(
                    id: "qwen2.5-coder:14b",
                    displayName: "Qwen 2.5 Coder 14B",
                    provider: .custom,
                    contextWindow: 128_000,
                    supportsThinking: false,
                    supportsVision: false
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
                    supportsVision: false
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

    init(
        id: String,
        displayName: String,
        provider: LCAgentProviderKind,
        contextWindow: Int = 128_000,
        supportsThinking: Bool = false,
        supportsVision: Bool = false
    ) {
        self.id = id
        self.displayName = displayName
        self.provider = provider
        self.contextWindow = contextWindow
        self.supportsThinking = supportsThinking
        self.supportsVision = supportsVision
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
    var oauthConfig: LCAgentOAuthConfig = LCAgentOAuthConfig()
    var enableThinking: Bool = true
    var maxTurns: Int = 30
    var autoCheckpoint: Bool = true

    init(
        activeProvider: LCAgentProviderKind = .anthropic,
        selectedModelByProvider: [String: String] = [:],
        customBaseURL: String = "http://127.0.0.1:11434/v1",
        customWireFormat: LCAgentWireFormat = .openAIChat,
        oauthConfig: LCAgentOAuthConfig = LCAgentOAuthConfig(),
        enableThinking: Bool = true,
        maxTurns: Int = 30,
        autoCheckpoint: Bool = true
    ) {
        self.activeProvider = activeProvider
        self.selectedModelByProvider = selectedModelByProvider
        self.customBaseURL = customBaseURL
        self.customWireFormat = customWireFormat
        self.oauthConfig = oauthConfig
        self.enableThinking = enableThinking
        self.maxTurns = maxTurns
        self.autoCheckpoint = autoCheckpoint
    }

    enum CodingKeys: String, CodingKey {
        case activeProvider
        case selectedModelByProvider
        case customBaseURL
        case customWireFormat
        case oauthConfig
        case enableThinking
        case maxTurns
        case autoCheckpoint
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.activeProvider = try container.decodeIfPresent(LCAgentProviderKind.self, forKey: .activeProvider) ?? .anthropic
        self.selectedModelByProvider = try container.decodeIfPresent([String: String].self, forKey: .selectedModelByProvider) ?? [:]
        self.customBaseURL = try container.decodeIfPresent(String.self, forKey: .customBaseURL) ?? "http://127.0.0.1:11434/v1"
        self.customWireFormat = try container.decodeIfPresent(LCAgentWireFormat.self, forKey: .customWireFormat) ?? .openAIChat
        self.oauthConfig = try container.decodeIfPresent(LCAgentOAuthConfig.self, forKey: .oauthConfig) ?? LCAgentOAuthConfig()
        self.enableThinking = try container.decodeIfPresent(Bool.self, forKey: .enableThinking) ?? true
        self.maxTurns = try container.decodeIfPresent(Int.self, forKey: .maxTurns) ?? 30
        self.autoCheckpoint = try container.decodeIfPresent(Bool.self, forKey: .autoCheckpoint) ?? true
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

    var activeWireFormat: LCAgentWireFormat {
        if activeProvider == .custom {
            return customWireFormat
        }
        return activeProvider.defaultWireFormat
    }

    var resolvedBaseURL: String {
        if activeProvider == .custom {
            return customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return activeProvider.defaultBaseURL
    }
}

// MARK: - Conversation Messages & Content Blocks

struct LCAgentToolCall: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String
    let inputJSON: String

    init(id: String, name: String, inputJSON: String) {
        self.id = id
        self.name = name
        self.inputJSON = inputJSON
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

    init(inputTokens: Int = 0, outputTokens: Int = 0, cachedTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedTokens = cachedTokens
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

    init(
        id: UUID = UUID(),
        role: LCAgentMessageRole,
        blocks: [LCAgentContentBlock],
        createdAt: Date = Date(),
        usage: LCAgentTokenUsage? = nil
    ) {
        self.id = id
        self.role = role
        self.blocks = blocks
        self.createdAt = createdAt
        self.usage = usage
    }

    var plainText: String {
        blocks.compactMap { block in
            if case .text(let text) = block {
                return text
            }
            return nil
        }.joined(separator: "\n")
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

    init(
        id: UUID = UUID(),
        filePath: String,
        addedLines: Int,
        removedLines: Int,
        diffPreview: String,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.filePath = filePath
        self.addedLines = addedLines
        self.removedLines = removedLines
        self.diffPreview = diffPreview
        self.timestamp = timestamp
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
        sdkVersion: String = "27.0",
        minimumIOSVersion: String = "16.0",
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
        wasInterrupted: Bool = false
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

    init(
        isRunning: Bool,
        phaseText: String,
        detailText: String,
        hasPendingQuestions: Bool,
        sessionTitle: String
    ) {
        self.isRunning = isRunning
        self.phaseText = phaseText
        self.detailText = detailText
        self.hasPendingQuestions = hasPendingQuestions
        self.sessionTitle = sessionTitle
    }

    static let idle = LCAgentStatusSummary(
        isRunning: false,
        phaseText: "Idle",
        detailText: "",
        hasPendingQuestions: false,
        sessionTitle: ""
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
        case .double(let value): return Int(value)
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

struct LCAgentToolDefinition: Sendable {
    let name: String
    let description: String
    let inputSchema: [String: LCJSONValue]

    init(name: String, description: String, inputSchema: [String: LCJSONValue]) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

// MARK: - Streaming Events & Errors

enum LCAgentStreamEvent: Sendable {
    case textDelta(String)
    case thinkingDelta(String)
    case toolInputDelta(id: String, name: String, partialJSON: String)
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
}
