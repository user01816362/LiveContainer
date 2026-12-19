//
//  LCAgentMemoryManager.swift
//  LiveContainerSwiftUI
//
//  Smart Auto Memory (structured memories.json + auto-generated <=200-line MEMORY.md)
//  with secret scrubbing, compact bounded prompt injection (<agent_memory>), incognito
//  write protection, and an off-main Cross-Session Chat Reader (`agent_sessions`).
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

// MARK: - Memory Manager & Cross-Session Reader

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

    // MARK: - Tool 1: agent_memory

    nonisolated static let agentMemoryToolDefinition = LCAgentToolDefinition(
        name: "agent_memory",
        description: "Read and manage persistent cross-session Agent Memory (stored in memories.json and auto-generated MEMORY.md). Use 'save' for durable user preferences, project architecture facts, workflows, and environment notes (never store API keys or secrets; secret scrubbing is enforced). Actions: 'list', 'search', 'save', 'update', 'delete', 'clear' (requires confirm=true), 'read_markdown'.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    ["list", "search", "save", "update", "delete", "clear", "read_markdown"],
                    "Memory operation to execute."
                ),
                "id": prop("string", "Memory entry ID (or unique prefix) for 'update' or 'delete'."),
                "title": prop("string", "Short descriptive title (max 160 chars) for 'save' or 'update'."),
                "content": prop("string", "Concise durable memory content (max 2000 chars) for 'save' or 'update'."),
                "category": enumProp(
                    LCAgentMemoryCategory.allCases.map(\.rawValue),
                    "Memory category: preference, project, workflow, environment, or fact."
                ),
                "scope": enumProp(
                    ["global", "project"],
                    "Scope for 'save', 'update', 'list', or 'clear' ('global' applies everywhere; 'project' ties to activeProjectId or project_id)."
                ),
                "project_id": prop("string", "Optional explicit Studio project ID override."),
                "pinned": prop("boolean", "Pin important memories so they are prioritized in new chats."),
                "query": prop("string", "Search query keywords for 'search'."),
                "limit": prop("integer", "Maximum number of entries to return (default 30, max 100)."),
                "confirm": prop("boolean", "Must be explicitly true for destructive 'clear'.")
            ],
            required: ["action"]
        ),
        executionMode: .serialMutating,
        group: .core,
        deferLoading: false
    )

    func executeAgentMemory(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        isIncognito: Bool
    ) async -> LCAgentToolExecutionOutcome {
        ensureLoaded()

        let action = (args["action"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        guard !action.isEmpty else {
            return Self.errorOutcome("Missing required parameter 'action'.")
        }

        if isIncognito && ["save", "update", "delete", "clear"].contains(action) {
            return Self.jsonOutcome([
                "ok": false,
                "incognito": true,
                "action": action,
                "message": "Memory writes are disabled while Incognito mode is active. Read-only actions ('list', 'search', 'read_markdown') remain available."
            ])
        }

        let limit = min(max(args["limit"]?.intValue ?? 30, 1), 100)
        let explicitProjectId = Self.normalizeProjectId(args["project_id"]?.stringValue)
        let scopeArg = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        switch action {
        case "list":
            let categoryFilter = args["category"]?.stringValue
                .flatMap { LCAgentMemoryCategory(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            var matched = entries
            if let categoryFilter {
                matched = matched.filter { $0.category == categoryFilter }
            }
            if scopeArg == "global" {
                matched = matched.filter { $0.projectId == nil }
            } else if scopeArg == "project" {
                let targetProj = explicitProjectId ?? Self.normalizeProjectId(activeProjectId)
                matched = matched.filter { $0.projectId == targetProj && targetProj != nil }
            } else if let explicitProjectId {
                matched = matched.filter { $0.projectId == nil || $0.projectId == explicitProjectId }
            }

            let items = matched.prefix(limit).map { Self.entryDictionary($0) }
            return Self.jsonOutcome([
                "ok": true,
                "total_count": matched.count,
                "returned_count": items.count,
                "entries": items
            ])

        case "search":
            let query = (args["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'query' for action 'search'.")
            }
            let categoryFilter = args["category"]?.stringValue
                .flatMap { LCAgentMemoryCategory(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            let targetProj = explicitProjectId ?? Self.normalizeProjectId(activeProjectId)
            let matches = searchMemories(
                query: query,
                projectId: targetProj,
                category: categoryFilter,
                includeOtherProjects: scopeArg != "project"
            )
            let items = matches.prefix(limit).map { Self.entryDictionary($0) }
            return Self.jsonOutcome([
                "ok": true,
                "query": query,
                "total_matches": matches.count,
                "returned_count": items.count,
                "entries": items
            ])

        case "read_markdown":
            let markdown = readMemoryMarkdown()
            return Self.jsonOutcome([
                "ok": true,
                "entry_count": entries.count,
                "markdown": markdown
            ])

        case "save":
            let title = args["title"]?.stringValue ?? ""
            let content = args["content"]?.stringValue ?? ""
            let categoryRaw = args["category"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "fact"
            guard let category = LCAgentMemoryCategory(rawValue: categoryRaw) else {
                return Self.errorOutcome("Invalid category '\(categoryRaw)'. Allowed: preference, project, workflow, environment, fact.")
            }
            let pinned = args["pinned"]?.boolValue ?? false
            let resolvedProjectId: String?
            if scopeArg == "global" {
                resolvedProjectId = nil
            } else if scopeArg == "project" || category == .project {
                resolvedProjectId = explicitProjectId ?? Self.normalizeProjectId(activeProjectId)
            } else {
                resolvedProjectId = explicitProjectId
            }

            do {
                let saved = try saveMemory(
                    title: title,
                    content: content,
                    category: category,
                    projectId: resolvedProjectId,
                    pinned: pinned
                )
                return Self.jsonOutcome([
                    "ok": true,
                    "action": "save",
                    "entry": Self.entryDictionary(saved),
                    "total_count": entries.count
                ])
            } catch {
                return Self.errorOutcome(error.localizedDescription)
            }

        case "update":
            let id = (args["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'id' for action 'update'.")
            }

            let newCategory: LCAgentMemoryCategory?
            if let rawCat = args["category"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !rawCat.isEmpty {
                guard let parsed = LCAgentMemoryCategory(rawValue: rawCat) else {
                    return Self.errorOutcome("Invalid category '\(rawCat)'. Allowed: preference, project, workflow, environment, fact.")
                }
                newCategory = parsed
            } else {
                newCategory = nil
            }

            let projectUpdate: String??
            if scopeArg == "global" {
                projectUpdate = .some(nil)
            } else if scopeArg == "project" {
                projectUpdate = .some(explicitProjectId ?? Self.normalizeProjectId(activeProjectId))
            } else if explicitProjectId != nil {
                projectUpdate = .some(explicitProjectId)
            } else {
                projectUpdate = nil
            }

            do {
                let updated = try updateMemory(
                    id: id,
                    title: args["title"]?.stringValue,
                    content: args["content"]?.stringValue,
                    category: newCategory,
                    projectId: projectUpdate,
                    pinned: args["pinned"]?.boolValue
                )
                return Self.jsonOutcome([
                    "ok": true,
                    "action": "update",
                    "entry": Self.entryDictionary(updated)
                ])
            } catch {
                return Self.errorOutcome(error.localizedDescription)
            }

        case "delete":
            let id = (args["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else {
                return Self.errorOutcome("Missing required parameter 'id' for action 'delete'.")
            }
            guard deleteMemory(id: id) else {
                return Self.errorOutcome("Memory entry '\(id)' was not found.")
            }
            return Self.jsonOutcome([
                "ok": true,
                "deleted_id": id,
                "remaining_count": entries.count
            ])

        case "clear":
            guard args["confirm"]?.boolValue == true else {
                return Self.errorOutcome("Clearing memories is destructive and requires 'confirm': true.")
            }
            let targetProjectId: String?
            if scopeArg == "project" {
                targetProjectId = explicitProjectId ?? Self.normalizeProjectId(activeProjectId)
                guard targetProjectId != nil else {
                    return Self.errorOutcome("No active project selected to clear project memories.")
                }
            } else {
                targetProjectId = explicitProjectId
            }
            let removed = clearMemories(projectId: targetProjectId)
            return Self.jsonOutcome([
                "ok": true,
                "removed_count": removed,
                "remaining_count": entries.count,
                "scope": targetProjectId ?? "all"
            ])

        default:
            return Self.errorOutcome(
                "Unknown agent_memory action '\(action)'. Allowed: list, search, save, update, delete, clear, read_markdown."
            )
        }
    }

    // MARK: - Tool 2: agent_sessions (Cross-Session Reader)

    nonisolated static let agentSessionsToolDefinition = LCAgentToolDefinition(
        name: "agent_sessions",
        description: "Inspect and search past saved Agent chat sessions on disk (read-only, skips incognito chats). Use 'list' to browse recent sessions with metadata and first-message snippets, 'search' for case-insensitive keyword search across past conversations, or 'read' to read paginated messages from a specific session ID.",
        inputSchema: schema(
            properties: [
                "action": enumProp(
                    ["list", "search", "read"],
                    "Cross-session reader action."
                ),
                "query": prop("string", "Case-insensitive keyword query for 'search'."),
                "session_id": prop("string", "Target session UUID (or unique prefix) for 'read'."),
                "project_id": prop("string", "Optional Studio project ID filter for 'list' or 'search'."),
                "offset": prop("integer", "Starting message index for 'read' (default 0)."),
                "limit": prop("integer", "Max items to return ('list': default 20 max 50; 'read': default 12 max 30; 'search': default 15 max 40).")
            ],
            required: ["action"]
        ),
        executionMode: .parallelReadOnly,
        group: .core,
        deferLoading: false
    )

    func executeAgentSessions(
        args: [String: LCJSONValue],
        sessionsDirectory: URL,
        activeSessionId: UUID?
    ) async -> LCAgentToolExecutionOutcome {
        let action = (args["action"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let query = (args["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionIdArg = (args["session_id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let projectFilter = Self.normalizeProjectId(args["project_id"]?.stringValue)
        let offset = max(0, args["offset"]?.intValue ?? 0)
        let rawLimit = args["limit"]?.intValue

        guard !action.isEmpty else {
            return Self.errorOutcome("Missing required parameter 'action'.")
        }

        return await Task.detached(priority: .userInitiated) {
            switch action {
            case "list":
                let limit = min(max(rawLimit ?? 20, 1), 50)
                return Self.performSessionsList(
                    sessionsDirectory: sessionsDirectory,
                    activeSessionId: activeSessionId,
                    projectFilter: projectFilter,
                    limit: limit
                )

            case "search":
                guard !query.isEmpty else {
                    return Self.errorOutcome("Missing required parameter 'query' for action 'search'.")
                }
                let limit = min(max(rawLimit ?? 15, 1), 40)
                return Self.performSessionsSearch(
                    sessionsDirectory: sessionsDirectory,
                    query: query,
                    projectFilter: projectFilter,
                    limit: limit
                )

            case "read":
                guard !sessionIdArg.isEmpty else {
                    return Self.errorOutcome("Missing required parameter 'session_id' for action 'read'.")
                }
                let limit = min(max(rawLimit ?? 12, 1), 30)
                return Self.performSessionRead(
                    sessionsDirectory: sessionsDirectory,
                    sessionIdQuery: sessionIdArg,
                    offset: offset,
                    limit: limit
                )

            default:
                return Self.errorOutcome(
                    "Unknown agent_sessions action '\(action)'. Allowed: list, search, read."
                )
            }
        }.value
    }

    // MARK: - Off-Main Session Helpers

    private nonisolated static func loadAllNonIncognitoThreads(
        from sessionsDirectory: URL
    ) -> [LCAgentSessionThread] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: sessionsDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let isoDecoder = makeDecoder()
        let fallbackDecoder = JSONDecoder()
        var threads: [LCAgentSessionThread] = []

        for url in urls where url.pathExtension.lowercased() == "json" && url.lastPathComponent != "index.json" {
            guard let data = try? Data(contentsOf: url) else { continue }
            if isIncognitoSerializedSession(data) {
                continue
            }
            if let thread = (try? isoDecoder.decode(LCAgentSessionThread.self, from: data))
                ?? (try? fallbackDecoder.decode(LCAgentSessionThread.self, from: data)) {
                threads.append(thread)
            }
        }

        threads.sort { $0.updatedAt > $1.updatedAt }
        return threads
    }

    private nonisolated static func isIncognitoSerializedSession(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return (obj["isIncognito"] as? Bool) == true
    }

    private nonisolated static func performSessionsList(
        sessionsDirectory: URL,
        activeSessionId: UUID?,
        projectFilter: String?,
        limit: Int
    ) -> LCAgentToolExecutionOutcome {
        var threads = loadAllNonIncognitoThreads(from: sessionsDirectory)
        if let projectFilter {
            threads = threads.filter { $0.projectId == projectFilter }
        }

        let items: [[String: Any]] = threads.prefix(limit).map { thread in
            let firstUserText = thread.messages
                .first(where: { $0.role == .user })?
                .displayText ?? ""
            let snippet = singleLine(firstUserText, maxChars: 180)
            var dict: [String: Any] = [
                "session_id": thread.id.uuidString,
                "title": thread.title,
                "updated_at": isoString(thread.updatedAt),
                "created_at": isoString(thread.createdAt),
                "message_count": thread.messages.count,
                "is_active": thread.id == activeSessionId,
                "first_user_snippet": snippet
            ]
            if let proj = thread.projectId {
                dict["project_id"] = proj
            }
            return dict
        }

        return jsonOutcome([
            "ok": true,
            "total_sessions": threads.count,
            "returned_count": items.count,
            "sessions": items
        ])
    }

    private nonisolated static func performSessionsSearch(
        sessionsDirectory: URL,
        query: String,
        projectFilter: String?,
        limit: Int
    ) -> LCAgentToolExecutionOutcome {
        var threads = loadAllNonIncognitoThreads(from: sessionsDirectory)
        if let projectFilter {
            threads = threads.filter { $0.projectId == projectFilter }
        }

        let loweredQuery = query.lowercased()
        let tokens = loweredQuery
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else {
            return errorOutcome("Search query must contain at least one keyword.")
        }

        var hits: [[String: Any]] = []

        for thread in threads {
            if hits.count >= limit { break }

            var matchedInThread = false
            for (idx, message) in thread.messages.enumerated() {
                if hits.count >= limit { break }
                let searchableText = extractSearchableMessageText(message)
                guard !searchableText.isEmpty else { continue }
                let lowered = searchableText.lowercased()
                let matchesExact = lowered.contains(loweredQuery)
                let matchesAllTokens = matchesExact || tokens.allSatisfy { lowered.contains($0) }
                guard matchesAllTokens else { continue }

                matchedInThread = true
                let anchor = matchesExact ? loweredQuery : tokens[0]
                let excerpt = makeSearchExcerpt(in: searchableText, matchingLowercased: anchor, maxChars: 240)
                var hit: [String: Any] = [
                    "session_id": thread.id.uuidString,
                    "title": thread.title,
                    "updated_at": isoString(thread.updatedAt),
                    "message_index": idx,
                    "role": message.role.rawValue,
                    "excerpt": excerpt
                ]
                if let proj = thread.projectId {
                    hit["project_id"] = proj
                }
                hits.append(hit)
            }

            if !matchedInThread && hits.count < limit {
                let loweredTitle = thread.title.lowercased()
                if loweredTitle.contains(loweredQuery) || tokens.allSatisfy({ loweredTitle.contains($0) }) {
                    var hit: [String: Any] = [
                        "session_id": thread.id.uuidString,
                        "title": thread.title,
                        "updated_at": isoString(thread.updatedAt),
                        "message_index": 0,
                        "role": "title",
                        "excerpt": thread.title
                    ]
                    if let proj = thread.projectId {
                        hit["project_id"] = proj
                    }
                    hits.append(hit)
                }
            }
        }

        return jsonOutcome([
            "ok": true,
            "query": query,
            "match_count": hits.count,
            "matches": hits
        ])
    }

    private nonisolated static func performSessionRead(
        sessionsDirectory: URL,
        sessionIdQuery: String,
        offset: Int,
        limit: Int
    ) -> LCAgentToolExecutionOutcome {
        let isoDecoder = makeDecoder()
        let fallbackDecoder = JSONDecoder()

        var resolvedThread: LCAgentSessionThread?

        // Fast path: exact UUID file lookup
        if let exactUUID = UUID(uuidString: sessionIdQuery) {
            let fileURL = sessionsDirectory.appendingPathComponent("\(exactUUID.uuidString).json")
            if let data = try? Data(contentsOf: fileURL), !isIncognitoSerializedSession(data) {
                resolvedThread = (try? isoDecoder.decode(LCAgentSessionThread.self, from: data))
                    ?? (try? fallbackDecoder.decode(LCAgentSessionThread.self, from: data))
            }
        }

        // Fallback: case-insensitive UUID prefix match across saved sessions
        if resolvedThread == nil {
            let loweredPrefix = sessionIdQuery.lowercased()
            let all = loadAllNonIncognitoThreads(from: sessionsDirectory)
            resolvedThread = all.first { $0.id.uuidString.lowercased().hasPrefix(loweredPrefix) }
        }

        guard let thread = resolvedThread else {
            return errorOutcome("Saved session '\(sessionIdQuery)' was not found.")
        }

        let total = thread.messages.count
        let clampedOffset = min(offset, total)
        let endIndex = min(total, clampedOffset + limit)

        var renderedMessages: [[String: Any]] = []
        if clampedOffset < endIndex {
            for idx in clampedOffset..<endIndex {
                let message = thread.messages[idx]
                renderedMessages.append(formatMessageForRead(message, index: idx))
            }
        }

        var response: [String: Any] = [
            "ok": true,
            "session_id": thread.id.uuidString,
            "title": thread.title,
            "created_at": isoString(thread.createdAt),
            "updated_at": isoString(thread.updatedAt),
            "total_messages": total,
            "offset": clampedOffset,
            "returned_count": renderedMessages.count,
            "has_more": endIndex < total,
            "messages": renderedMessages
        ]
        if let proj = thread.projectId {
            response["project_id"] = proj
        }
        return jsonOutcome(response)
    }

    private nonisolated static func extractSearchableMessageText(_ message: LCAgentMessage) -> String {
        var parts: [String] = []
        for block in message.blocks {
            switch block {
            case .text(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parts.append(trimmed)
                }
            case .toolResult(let payload):
                let trimmed = payload.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    parts.append(String(trimmed.prefix(1_200)))
                }
            case .thinking, .toolUse, .image, .providerReasoning:
                continue
            }
        }
        return parts.joined(separator: "\n")
    }

    private nonisolated static func formatMessageForRead(_ message: LCAgentMessage, index: Int) -> [String: Any] {
        var blockParts: [String] = []
        for block in message.blocks {
            switch block {
            case .text(let text):
                let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    blockParts.append(truncateChars(cleaned, maxChars: 2_000))
                }
            case .thinking(let thought):
                let snippet = singleLine(thought, maxChars: 240)
                if !snippet.isEmpty {
                    blockParts.append("[thinking] \(snippet)")
                }
            case .providerReasoning(_, let text, _, _):
                if let text {
                    let snippet = singleLine(text, maxChars: 240)
                    if !snippet.isEmpty {
                        blockParts.append("[reasoning] \(snippet)")
                    }
                }
            case .toolUse(let call):
                let argsSnippet = singleLine(call.inputJSON, maxChars: 300)
                blockParts.append("[tool_use: \(call.name)] \(argsSnippet)")
            case .toolResult(let payload):
                let status = payload.isError ? "error" : "ok"
                let snippet = truncateChars(payload.content.trimmingCharacters(in: .whitespacesAndNewlines), maxChars: 800)
                let imageNote = payload.imageBase64 != nil ? " (+image omitted)" : ""
                blockParts.append("[tool_result: \(payload.name) (\(status))\(imageNote)] \(snippet)")
            case .image(_, let mimeType, let caption):
                if let caption, !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    blockParts.append("[image: \(mimeType) — \(singleLine(caption, maxChars: 120))]")
                } else {
                    blockParts.append("[image: \(mimeType), base64 omitted]")
                }
            }
        }

        return [
            "index": index,
            "role": message.role.rawValue,
            "created_at": isoString(message.createdAt),
            "content": blockParts.joined(separator: "\n")
        ]
    }

    private nonisolated static func makeSearchExcerpt(
        in text: String,
        matchingLowercased needle: String,
        maxChars: Int
    ) -> String {
        let single = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        guard single.count > maxChars else { return single }

        let lowered = single.lowercased()
        guard let range = lowered.range(of: needle) else {
            return String(single.prefix(maxChars - 1)) + "…"
        }

        let matchOffset = lowered.distance(from: lowered.startIndex, to: range.lowerBound)
        let startOffset = max(0, matchOffset - maxChars / 3)
        let startIdx = single.index(single.startIndex, offsetBy: min(startOffset, single.count))
        let remaining = single.distance(from: startIdx, to: single.endIndex)
        let take = min(remaining, maxChars)
        let endIdx = single.index(startIdx, offsetBy: take)

        var excerpt = String(single[startIdx..<endIdx]).trimmingCharacters(in: .whitespaces)
        if startOffset > 0 {
            excerpt = "…" + excerpt
        }
        if endIdx < single.endIndex {
            excerpt += "…"
        }
        return excerpt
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

    private nonisolated static func normalizeProjectId(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              trimmed.lowercased() != "global",
              trimmed.lowercased() != "none" else {
            return nil
        }
        return trimmed
    }

    private nonisolated static func singleLine(_ text: String, maxChars: Int) -> String {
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

    private nonisolated static func truncateChars(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        return String(text.prefix(maxChars)) + "\n…[truncated]"
    }

    private nonisolated static func entryDictionary(_ entry: LCAgentMemoryEntry) -> [String: Any] {
        var dict: [String: Any] = [
            "id": entry.id,
            "title": entry.title,
            "content": entry.content,
            "category": entry.category.rawValue,
            "scope": entry.projectId == nil ? "global" : "project",
            "pinned": entry.pinned,
            "created_at": isoString(entry.createdAt),
            "updated_at": isoString(entry.updatedAt)
        ]
        if let projectId = entry.projectId {
            dict["project_id"] = projectId
        }
        return dict
    }

    private nonisolated static func isoString(_ date: Date) -> String {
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

    private nonisolated static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private nonisolated static func jsonOutcome(_ object: [String: Any]) -> LCAgentToolExecutionOutcome {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to serialize memory response.")
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: text))
    }

    private nonisolated static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: message), isError: true)
    }

    private nonisolated static func schema(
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

    private nonisolated static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private nonisolated static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description)
        ])
    }
}
