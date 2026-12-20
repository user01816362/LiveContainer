//
//  LCAgentMemoryManager.swift
//  LiveContainerSwiftUI
//
//  Smart Auto Memory (structured memories.json + auto-generated <=200-line MEMORY.md)
//  with secret scrubbing, compact bounded prompt injection (<agent_memory>), and
//  incognito write protection.
//

import Foundation
import Observation

// MARK: - Models & Errors

enum LCAgentMemoryCategory: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case preference
    case project
    case workflow
    case environment
    case fact

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .preference:
            return "Preference"
        case .project:
            return "Project"
        case .workflow:
            return "Workflow"
        case .environment:
            return "Environment"
        case .fact:
            return "Fact"
        }
    }

    var iconName: String {
        switch self {
        case .preference:
            return "slider.horizontal.3"
        case .project:
            return "folder.fill"
        case .workflow:
            return "arrow.triangle.branch"
        case .environment:
            return "desktopcomputer"
        case .fact:
            return "bookmark.fill"
        }
    }
}

struct LCAgentMemoryEntry: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var title: String
    var content: String
    var category: LCAgentMemoryCategory
    var projectId: String?
    var pinned: Bool
    let createdAt: Date
    var updatedAt: Date

    init(
        id: String = String(UUID().uuidString.prefix(12)).lowercased(),
        title: String,
        content: String,
        category: LCAgentMemoryCategory = .fact,
        projectId: String? = nil,
        pinned: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.content = content
        self.category = category
        self.projectId = projectId
        self.pinned = pinned
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

enum LCAgentMemoryError: LocalizedError, Sendable {
    case emptyTitle
    case emptyContent
    case memoryNotFound(String)
    case capacityFull(Int)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyTitle:
            return "Memory title must not be empty."
        case .emptyContent:
            return "Memory content must not be empty."
        case .memoryNotFound(let id):
            return "Memory entry '\(id)' was not found."
        case .capacityFull(let limit):
            return "Memory store reached its maximum capacity of \(limit) pinned entries. Unpin or delete an entry before saving a new one."
        case .ioFailed(let detail):
            return "Memory storage I/O error: \(detail)"
        }
    }
}

private struct LCAgentMemoryStoreEnvelope: Codable, Sendable {
    let schemaVersion: Int
    let updatedAt: Date
    let entries: [LCAgentMemoryEntry]
}

// MARK: - Memory Manager

@MainActor
@Observable
final class LCAgentMemoryManager {
    static let shared = LCAgentMemoryManager()

    private(set) var entries: [LCAgentMemoryEntry] = []

    @ObservationIgnored private var hasLoaded = false

    nonisolated static let maxEntries = 200
    nonisolated static let maxEntryTitleChars = 160
    nonisolated static let maxEntryContentChars = 2_000
    nonisolated static let maxMarkdownLines = 200

    nonisolated static var memoryDirectoryURL: URL {
        LCPath.agentDataPath.appendingPathComponent("Memory", isDirectory: true)
    }

    nonisolated static var memoriesJSONURL: URL {
        memoryDirectoryURL.appendingPathComponent("memories.json")
    }

    nonisolated static var memoryMarkdownURL: URL {
        memoryDirectoryURL.appendingPathComponent("MEMORY.md")
    }

    private init() {}

    // MARK: - Loading & Persistence

    func ensureLoaded() {
        guard !hasLoaded else { return }
        hasLoaded = true
        entries = Self.loadEntriesFromDisk()
    }

    func reloadFromDisk() {
        hasLoaded = true
        entries = Self.loadEntriesFromDisk()
    }

    // MARK: - CRUD Operations

    @discardableResult
    func saveMemory(
        title: String,
        content: String,
        category: LCAgentMemoryCategory = .fact,
        projectId: String? = nil,
        pinned: Bool = false
    ) throws -> LCAgentMemoryEntry {
        ensureLoaded()

        let sanitizedTitle = Self.sanitizeTitle(title)
        guard !sanitizedTitle.isEmpty else {
            throw LCAgentMemoryError.emptyTitle
        }
        let sanitizedContent = Self.sanitizeContent(content)
        guard !sanitizedContent.isEmpty else {
            throw LCAgentMemoryError.emptyContent
        }
        let normalizedProjectId = Self.normalizeProjectId(projectId)

        let now = Date()

        // Upsert if an entry with the exact same normalized title & scope already exists.
        if let existingIndex = entries.firstIndex(where: {
            $0.projectId == normalizedProjectId &&
            $0.title.caseInsensitiveCompare(sanitizedTitle) == .orderedSame
        }) {
            var updated = entries[existingIndex]
            updated.title = sanitizedTitle
            updated.content = sanitizedContent
            updated.category = category
            updated.pinned = pinned
            updated.updatedAt = now
            entries[existingIndex] = updated
            sortAndPersist()
            return updated
        }

        if entries.count >= Self.maxEntries {
            if let evictIndex = entries
                .enumerated()
                .filter({ !$0.element.pinned })
                .min(by: { $0.element.updatedAt < $1.element.updatedAt })?
                .offset {
                entries.remove(at: evictIndex)
            } else {
                throw LCAgentMemoryError.capacityFull(Self.maxEntries)
            }
        }

        let entry = LCAgentMemoryEntry(
            title: sanitizedTitle,
            content: sanitizedContent,
            category: category,
            projectId: normalizedProjectId,
            pinned: pinned,
            createdAt: now,
            updatedAt: now
        )
        entries.append(entry)
        sortAndPersist()
        return entry
    }

    @discardableResult
    func updateMemory(
        id: String,
        title: String? = nil,
        content: String? = nil,
        category: LCAgentMemoryCategory? = nil,
        projectId: String?? = nil,
        pinned: Bool? = nil
    ) throws -> LCAgentMemoryEntry {
        ensureLoaded()
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = findEntryIndex(matchingId: trimmedId) else {
            throw LCAgentMemoryError.memoryNotFound(trimmedId)
        }

        var entry = entries[index]
        if let newTitle = title {
            let cleanTitle = Self.sanitizeTitle(newTitle)
            guard !cleanTitle.isEmpty else {
                throw LCAgentMemoryError.emptyTitle
            }
            entry.title = cleanTitle
        }
        if let newContent = content {
            let cleanContent = Self.sanitizeContent(newContent)
            guard !cleanContent.isEmpty else {
                throw LCAgentMemoryError.emptyContent
            }
            entry.content = cleanContent
        }
        if let newCategory = category {
            entry.category = newCategory
        }
        if let newProjectId = projectId {
            entry.projectId = Self.normalizeProjectId(newProjectId)
        }
        if let newPinned = pinned {
            entry.pinned = newPinned
        }
        entry.updatedAt = Date()
        entries[index] = entry
        sortAndPersist()
        return entry
    }

    @discardableResult
    func deleteMemory(id: String) -> Bool {
        ensureLoaded()
        let trimmedId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let index = findEntryIndex(matchingId: trimmedId) else {
            return false
        }
        entries.remove(at: index)
        sortAndPersist()
        return true
    }

    @discardableResult
    func clearMemories(projectId: String? = nil) -> Int {
        ensureLoaded()
        let before = entries.count
        if let normalizedProjectId = Self.normalizeProjectId(projectId) {
            entries.removeAll { $0.projectId == normalizedProjectId }
        } else {
            entries.removeAll()
        }
        let removed = before - entries.count
        if removed > 0 {
            sortAndPersist()
        }
        return removed
    }

    func searchMemories(
        query: String,
        projectId: String? = nil,
        category: LCAgentMemoryCategory? = nil,
        includeOtherProjects: Bool = true
    ) -> [LCAgentMemoryEntry] {
        ensureLoaded()
        let tokens = query
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        let normalizedProjectId = Self.normalizeProjectId(projectId)

        let filtered = entries.filter { entry in
            if let category, entry.category != category {
                return false
            }
            if !includeOtherProjects, let normalizedProjectId {
                if let entryProj = entry.projectId, entryProj != normalizedProjectId {
                    return false
                }
            }
            guard !tokens.isEmpty else { return true }
            let haystack = "\(entry.title) \(entry.content) \(entry.category.rawValue) \(entry.projectId ?? "global")".lowercased()
            return tokens.allSatisfy { haystack.contains($0) }
        }

        return filtered.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            let lhsMatchesProj = (normalizedProjectId != nil && lhs.projectId == normalizedProjectId)
            let rhsMatchesProj = (normalizedProjectId != nil && rhs.projectId == normalizedProjectId)
            if lhsMatchesProj != rhsMatchesProj { return lhsMatchesProj }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    func readMemoryMarkdown() -> String {
        ensureLoaded()
        if let diskText = try? String(contentsOf: Self.memoryMarkdownURL, encoding: .utf8),
           !diskText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return LCAgentKeychain.scrubSecrets(from: diskText)
        }
        return Self.renderMemoryMarkdown(entries: entries)
    }

    // MARK: - Compact New-Chat Prompt Injection

    /// Selects pinned entries + most-recently-updated entries matching `projectId` or global,
    /// formatted concisely inside `<agent_memory>...</agent_memory>` and strictly bounded to `maxChars`.
    func memoryIndexForPrompt(projectId: String?, maxChars: Int = 3_200) -> String? {
        ensureLoaded()
        let normalizedProjectId = Self.normalizeProjectId(projectId)
        let eligible = entries.filter { entry in
            entry.projectId == nil || (normalizedProjectId != nil && entry.projectId == normalizedProjectId)
        }
        guard !eligible.isEmpty else { return nil }

        let ranked = eligible.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            let lhsIsProject = (normalizedProjectId != nil && lhs.projectId == normalizedProjectId)
            let rhsIsProject = (normalizedProjectId != nil && rhs.projectId == normalizedProjectId)
            if lhsIsProject != rhsIsProject { return lhsIsProject }
            return lhs.updatedAt > rhs.updatedAt
        }

        let budget = max(256, maxChars)
        let header = "<agent_memory>\n"
        let footerNote = "\nUse agent_memory(action: \"search\"|\"list\") for full or older memories.\n</agent_memory>"
        let overhead = header.count + footerNote.count
        let lineBudget = max(64, budget - overhead)

        var bodyLines: [String] = []
        var usedChars = 0
        var omittedCount = 0

        for entry in ranked {
            let scopeTag = entry.projectId == nil ? "global" : "project"
            let pinTag = entry.pinned ? ",pinned" : ""
            let titleOneLine = Self.singleLine(entry.title, maxChars: 72)
            let contentOneLine = Self.singleLine(entry.content, maxChars: 220)
            let line = "- [\(entry.category.rawValue),\(scopeTag)\(pinTag)] \(titleOneLine): \(contentOneLine)"
            let separatorCost = bodyLines.isEmpty ? 0 : 1

            if usedChars + separatorCost + line.count > lineBudget {
                // If nothing has been added yet, include a truncated first line so we never return empty.
                if bodyLines.isEmpty {
                    let allowed = max(16, lineBudget - 1)
                    bodyLines.append(String(line.prefix(allowed)) + "…")
                    usedChars = bodyLines[0].count
                }
                omittedCount = ranked.count - bodyLines.count
                break
            }
            bodyLines.append(line)
            usedChars += separatorCost + line.count
        }

        var footer = footerNote
        if omittedCount > 0 {
            let extra = "\n(+\(omittedCount) more memories available via agent_memory)"
            if header.count + usedChars + extra.count + footer.count <= budget {
                footer = extra + footer
            }
        }

        let assembled = header + bodyLines.joined(separator: "\n") + footer
        return LCAgentKeychain.scrubSecrets(from: assembled)
    }

    // MARK: - Disk I/O & MEMORY.md Generation

    private func findEntryIndex(matchingId id: String) -> Int? {
        if let exact = entries.firstIndex(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) {
            return exact
        }
        let lowered = id.lowercased()
        guard !lowered.isEmpty else { return nil }
        let prefixMatches = entries.indices.filter { entries[$0].id.lowercased().hasPrefix(lowered) }
        return prefixMatches.count == 1 ? prefixMatches[0] : nil
    }

    private func sortAndPersist() {
        entries.sort { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            return lhs.updatedAt > rhs.updatedAt
        }
        Self.persistEntriesToDisk(entries)
    }

    private nonisolated static func loadEntriesFromDisk() -> [LCAgentMemoryEntry] {
        guard let data = try? Data(contentsOf: memoriesJSONURL) else {
            return []
        }
        let decoder = makeDecoder()
        if let envelope = try? decoder.decode(LCAgentMemoryStoreEnvelope.self, from: data) {
            return envelope.entries
        }
        if let direct = try? decoder.decode([LCAgentMemoryEntry].self, from: data) {
            return direct
        }
        if let fallback = try? JSONDecoder().decode([LCAgentMemoryEntry].self, from: data) {
            return fallback
        }
        return []
    }

    private nonisolated static func persistEntriesToDisk(_ entries: [LCAgentMemoryEntry]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: memoryDirectoryURL, withIntermediateDirectories: true)

        let envelope = LCAgentMemoryStoreEnvelope(
            schemaVersion: 1,
            updatedAt: Date(),
            entries: entries
        )
        if let data = try? makeEncoder().encode(envelope) {
            try? data.write(to: memoriesJSONURL, options: .atomic)
        }

        let markdown = renderMemoryMarkdown(entries: entries)
        if let mdData = markdown.data(using: .utf8) {
            try? mdData.write(to: memoryMarkdownURL, options: .atomic)
        }
    }

    private nonisolated static func renderMemoryMarkdown(entries: [LCAgentMemoryEntry]) -> String {
        var lines: [String] = [
            "# LiveContainer Agent Memory",
            "",
            "> Auto-generated from `memories.json`. Sensitive credentials are automatically scrubbed.",
            ""
        ]

        if entries.isEmpty {
            lines.append("_No saved memories yet._")
            return lines.joined(separator: "\n") + "\n"
        }

        let pinnedEntries = entries.filter(\.pinned)
        let unpinnedGlobal = entries.filter { !$0.pinned && $0.projectId == nil }
        let unpinnedProject = entries.filter { !$0.pinned && $0.projectId != nil }

        func appendSection(title: String, items: [LCAgentMemoryEntry]) {
            guard !items.isEmpty else { return }
            lines.append("## \(title)")
            for entry in items {
                let scopeLabel = entry.projectId.map { "project:\($0)" } ?? "global"
                let oneLineTitle = singleLine(entry.title, maxChars: 100)
                let oneLineContent = singleLine(entry.content, maxChars: 240)
                lines.append("- **\(oneLineTitle)** `[\(entry.category.rawValue) · \(scopeLabel) · \(entry.id)]`: \(oneLineContent)")
            }
            lines.append("")
        }

        appendSection(title: "Pinned", items: pinnedEntries)
        appendSection(title: "Global Memories", items: unpinnedGlobal)
        appendSection(title: "Project Memories", items: unpinnedProject)

        if lines.count > maxMarkdownLines {
            let truncated = Array(lines.prefix(maxMarkdownLines - 1))
                + ["_…truncated at \(maxMarkdownLines) lines; query `agent_memory` for full list._"]
            return truncated.joined(separator: "\n") + "\n"
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - Formatting, Sanitization & Schema Helpers

    private nonisolated static func sanitizeTitle(_ raw: String) -> String {
        let scrubbed = LCAgentKeychain.scrubSecrets(from: raw)
        let collapsed = singleLine(scrubbed, maxChars: maxEntryTitleChars)
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private nonisolated static func sanitizeContent(_ raw: String) -> String {
        let scrubbed = LCAgentKeychain.scrubSecrets(from: raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if scrubbed.count <= maxEntryContentChars {
            return scrubbed
        }
        return String(scrubbed.prefix(maxEntryContentChars))
    }

    nonisolated static func normalizeProjectId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "global",
              trimmed.lowercased() != "none" else {
            return nil
        }
        return trimmed
    }

    nonisolated static func singleLine(_ text: String, maxChars: Int) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        if collapsed.count <= maxChars {
            return collapsed
        }
        return String(collapsed.prefix(max(1, maxChars - 1))) + "…"
    }

    nonisolated static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    nonisolated static func jsonOutcome(_ object: [String: Any]) -> LCAgentToolExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to serialize memory response.")
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: text))
    }

    nonisolated static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: message), isError: true)
    }

    nonisolated static func schema(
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

    nonisolated static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    nonisolated static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description)
        ])
    }
}
