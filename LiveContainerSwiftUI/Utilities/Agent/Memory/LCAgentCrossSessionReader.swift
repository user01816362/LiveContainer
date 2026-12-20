//
//  LCAgentCrossSessionReader.swift
//  LiveContainerSwiftUI
//
//  Off-main Cross-Session Chat Reader (`agent_sessions` tool) for LCAgentMemoryManager.
//

import Foundation

extension LCAgentMemoryManager {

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

    private nonisolated static func truncateChars(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        return String(text.prefix(maxChars)) + "\n…[truncated]"
    }
}
