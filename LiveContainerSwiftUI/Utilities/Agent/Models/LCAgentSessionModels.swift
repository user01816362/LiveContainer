//
//  LCAgentSessionModels.swift
//  LiveContainerSwiftUI
//
//  Agent session threads, summaries, live previews, file changes, checkpoints, questions, reviews, and projects.
//

import Foundation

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
