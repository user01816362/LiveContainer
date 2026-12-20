//
//  LCAgentMemoryToolAdapter.swift
//  LiveContainerSwiftUI
//
//  Agent tool definition (`agent_memory`) and execution handler for LCAgentMemoryManager.
//

import Foundation

extension LCAgentMemoryManager {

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
}
