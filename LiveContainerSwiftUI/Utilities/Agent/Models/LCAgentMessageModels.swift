//
//  LCAgentMessageModels.swift
//  LiveContainerSwiftUI
//
//  Conversation messages, content blocks, attachments, steering updates, token usage, and turn variants.
//

import Foundation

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
