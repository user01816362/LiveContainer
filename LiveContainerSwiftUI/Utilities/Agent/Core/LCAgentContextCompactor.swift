//
//  LCAgentContextCompactor.swift
//  LiveContainerSwiftUI
//
//  Two-stage non-destructive context compaction + persistent per-dump RE memory:
//  - Stage 1: Sliding 32k-token tool-output protection window pruning older bulky
//    tool outputs while preserving spill_ids and high-value summary/patch/note tools.
//  - Stage 2: Deterministic `<session_handoff>` synthesis when dropping oldest turn
//    groups so user goals, active app/bundle IDs, Mach-O UUIDs, verified vmaddr/offset
//    bookmarks, completed mutations, and spill_ids survive long sessions.
//  - Persistent per-dump RE memory (`notes/re_bookmarks.json` + `notes/findings.md`).
//

import Foundation

struct LCREBookmark: Codable, Equatable, Hashable, Sendable {
    let label: String
    let vmaddr: String?
    let fileOffset: String?
    let symbol: String?
    let machOUUID: String?
    let note: String?
    let updatedAt: String
}

enum LCAgentContextCompactor {
    static let protectedToolOutputTokenBudget = 32_000
    static let tightToolOutputTokenBudget = 8_000
    static let maxREMemorySummaryChars = 1_500
    static let maxHandoffChars = 2_400

    static let alwaysProtectedToolNames: Set<String> = [
        "dump_write_note", "update_project_notes", "binary_patch_macho", "crash_report_analyze"
    ]

    private static let spillRegex = #"spill_id[=:]\s*['"]([A-Za-z0-9._-]{4,96})['"]"#
    private static let uuidRegex = #"\b([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\b"#
    private static let dumpIdRegex = #"dump_?[iI]d[=:]\s*['"]?([A-Za-z0-9._-]{4,80})['"]?"#
    private static let bundleIdRegex = #"(?:bundle_?[iI]d|CFBundleIdentifier)[=:\s]+['"]?([A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+){2,})['"]?"#

    // MARK: - Two-Stage Compaction

    static func compactMessagesForAPI(
        _ messages: [LCAgentMessage],
        contextWindow: Int,
        reservedOverheadTokens: Int = 0
    ) -> [LCAgentMessage] {
        guard !messages.isEmpty else { return [] }
        let targetBudget = max(512, Int(Double(max(512, max(0, contextWindow) - max(0, reservedOverheadTokens))) * 0.78))
        let initialTokens = estimateTokenCount(messages)
        if initialTokens <= targetBudget {
            return messages
        }

        var compacted = stageOneSlidingPrune(messages, protectedToolTokens: protectedToolOutputTokenBudget, aggressiveTextTrim: false)
        if estimateTokenCount(compacted) <= targetBudget { return compacted }

        compacted = stageOneSlidingPrune(messages, protectedToolTokens: tightToolOutputTokenBudget, aggressiveTextTrim: true)
        if estimateTokenCount(compacted) <= targetBudget { return compacted }

        let groups = groupAtomicTurns(compacted)
        guard groups.count > 2 else { return compacted }

        let firstGroup = groups[0]
        var keptTail: [[LCAgentMessage]] = []
        var usedTokens = estimateTokenCount(firstGroup) + 650
        for group in groups.dropFirst().reversed() {
            let groupTokens = estimateTokenCount(group)
            if usedTokens + groupTokens <= targetBudget || keptTail.isEmpty {
                keptTail.insert(group, at: 0)
                usedTokens += groupTokens
            } else { break }
        }

        let droppedCount = groups.count - 1 - keptTail.count
        var result = firstGroup
        if droppedCount > 0 {
            let handoff = buildSessionHandoff(from: Array(groups[1..<(1 + droppedCount)]), droppedGroupCount: droppedCount)
            result.append(LCAgentMessage(role: .user, blocks: [.text(handoff)]))
        }
        for group in keptTail { result.append(contentsOf: group) }
        return result
    }

    // MARK: - Stage 1: Sliding Tool-Output Protection

    private static func stageOneSlidingPrune(_ messages: [LCAgentMessage], protectedToolTokens: Int, aggressiveTextTrim: Bool) -> [LCAgentMessage] {
        var protectedIDs: Set<String> = [], accumulatedTokens = 0
        outer: for msg in messages.reversed() {
            for block in msg.blocks.reversed() {
                if case .toolResult(let payload) = block {
                    let tokens = max(1, estimateToolResultChars(payload) / 4)
                    if accumulatedTokens == 0 || accumulatedTokens + tokens <= protectedToolTokens {
                        protectedIDs.insert(payload.toolUseId); accumulatedTokens += tokens
                    } else { break outer }
                }
            }
        }
        let lastGenuineUserIndex: Int? = messages.lastIndex { msg in
            guard msg.role == .user else { return false }
            return msg.blocks.contains { block in
                if case .toolResult = block { return false }
                return true
            }
        }
        let recentCutoff = max(0, messages.count - (aggressiveTextTrim ? 2 : 6))
        let toolInputLimit = aggressiveTextTrim ? 320 : 1_000
        let toolOutputLimit = aggressiveTextTrim ? 320 : 600
        return messages.enumerated().map { index, message in
            let isOlder = index < recentCutoff
            let preserveActiveReasoning = message.role == .assistant
                && lastGenuineUserIndex.map { index >= $0 } == true
            var blocks: [LCAgentContentBlock] = []
            blocks.reserveCapacity(message.blocks.count)
            for block in message.blocks {
                switch block {
                case .thinking: continue
                case .providerReasoning(let provider, let text, let sig, let opaque):
                    if !isOlder || preserveActiveReasoning { blocks.append(.providerReasoning(provider: provider, text: text, signature: sig, opaqueData: opaque)) }
                case .text(let text):
                    blocks.append((isOlder && aggressiveTextTrim && text.count > 2_000) ? .text("\(String(text.prefix(600)))\n… [Compacted earlier text: \(text.count) chars]") : .text(text))
                case .toolUse(let call):
                    if isOlder && call.inputJSON.count > toolInputLimit && (call.name == "write_file" || call.name == "edit_file") {
                        let summaryObj = ["path": call.decodedArguments()?["path"]?.stringValue ?? "", "_compacted": "Earlier \(call.name) (\(call.inputJSON.count) chars) omitted"]
                        let json = (try? JSONSerialization.data(withJSONObject: summaryObj, options: [.sortedKeys])).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                        blocks.append(.toolUse(LCAgentToolCall(id: call.id, name: call.name, inputJSON: json, thoughtSignature: call.thoughtSignature)))
                    } else { blocks.append(.toolUse(call)) }
                case .toolResult(let payload):
                    let protected = protectedIDs.contains(payload.toolUseId) || alwaysProtectedToolNames.contains(payload.name)
                    if protected {
                        if isOlder && payload.imageBase64 != nil {
                            let head = firstNonEmptyLine(of: payload.content)
                            blocks.append(.toolResult(LCAgentToolResultPayload(toolUseId: payload.toolUseId, name: payload.name, content: head.isEmpty ? "[Earlier screenshot image omitted]" : "\(head) [Earlier screenshot image omitted]", isError: payload.isError, imageBase64: nil)))
                        } else { blocks.append(.toolResult(payload)) }
                    } else if payload.imageBase64 != nil || payload.content.count > toolOutputLimit {
                        let sid = extractCaptures(spillRegex, in: payload.content).first
                        let hint = sid.map { "call read_tool_output(spill_id: \"\($0)\") or re-run" } ?? "see spill_id or re-run"
                        blocks.append(.toolResult(LCAgentToolResultPayload(toolUseId: payload.toolUseId, name: payload.name, content: "[Pruned \(payload.name) output (\(payload.content.count) chars) — \(hint)]", isError: payload.isError, imageBase64: nil)))
                    } else { blocks.append(.toolResult(payload)) }
                case .image(let b64, let mime, let caption):
                    blocks.append(isOlder ? .text("[Earlier image omitted during compaction]") : .image(dataBase64: b64, mimeType: mime, caption: caption))
                }
            }
            if blocks.isEmpty { blocks.append(.text("")) }
            return LCAgentMessage(id: message.id, role: message.role, blocks: blocks, createdAt: message.createdAt, usage: message.usage, attachedContextLabels: message.attachedContextLabels)
        }
    }

    // MARK: - Stage 2: Deterministic `<session_handoff>` Synthesis

    static func buildSessionHandoff(from droppedGroups: [[LCAgentMessage]], droppedGroupCount: Int) -> String {
        var goals: [String] = [], ids: [String] = [], uuids: [String] = []
        var bookmarks: [String] = [], mutations: [String] = [], spillIDs: [String] = []
        let mutatingTools: Set<String> = ["write_file", "edit_file", "delete_file", "binary_patch_macho", "ipa_repack_and_sign", "dump_write_note", "update_project_notes"]

        func add(_ val: String, to list: inout [String], cap: Int) {
            let t = val.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty && list.count < cap && !list.contains(t) { list.append(t) }
        }

        for group in droppedGroups {
            for message in group {
                for block in message.blocks {
                    switch block {
                    case .text(let text):
                        if message.role == .user {
                            let line = firstNonEmptyLine(of: text)
                            if !line.isEmpty && !line.hasPrefix("<session_handoff>") { add(String(line.prefix(140)), to: &goals, cap: 5) }
                        }
                        for id in extractBundleAndDumpIDs(from: text) { add(id, to: &ids, cap: 8) }
                    case .toolUse(let call):
                        let args = call.decodedArguments() ?? [:]
                        if let b = args["bundle_id"]?.stringValue { add("bundle:\(b)", to: &ids, cap: 8) }
                        if let d = args["dump_id"]?.stringValue { add("dump:\(d)", to: &ids, cap: 8) }
                        if mutatingTools.contains(call.name) {
                            let target = args["path"]?.stringValue ?? args["binary_path"]?.stringValue ?? args["dump_id"]?.stringValue ?? args["bundle_id"]?.stringValue ?? ""
                            add(target.isEmpty ? call.name : "\(call.name)(\(target))", to: &mutations, cap: 12)
                        }
                    case .toolResult(let payload):
                        for id in extractBundleAndDumpIDs(from: payload.content) { add(id, to: &ids, cap: 8) }
                        for u in extractCaptures(uuidRegex, in: payload.content) { add(u, to: &uuids, cap: 6) }
                        for line in payload.content.components(separatedBy: .newlines) where bookmarks.count < 10 {
                            if line.contains("vmaddr") || line.contains("// IMP") || line.contains("file_offset") { add(String(line.prefix(110)), to: &bookmarks, cap: 10) }
                        }
                        for s in extractCaptures(spillRegex, in: payload.content) { add(s, to: &spillIDs, cap: 10) }
                    case .thinking, .providerReasoning, .image: break
                    }
                }
            }
        }

        var lines = ["<session_handoff compacted_turn_groups=\"\(droppedGroupCount)\">"]
        if !goals.isEmpty { lines.append("User goals:\n" + goals.map { "- \($0)" }.joined(separator: "\n")) }
        if !ids.isEmpty { lines.append("Active apps/dumps: \(ids.joined(separator: ", "))") }
        if !uuids.isEmpty { lines.append("Mach-O UUIDs: \(uuids.joined(separator: ", "))") }
        if !bookmarks.isEmpty { lines.append("Verified vmaddr/offset bookmarks:\n" + bookmarks.map { "- \($0)" }.joined(separator: "\n")) }
        if !mutations.isEmpty { lines.append("Completed mutations: \(mutations.joined(separator: ", "))") }
        if !spillIDs.isEmpty { lines.append("Retrievable spill_ids: \(spillIDs.joined(separator: ", "))") }
        lines.append("</session_handoff>")
        let joined = lines.joined(separator: "\n")
        return joined.count <= maxHandoffChars ? joined : String(joined.prefix(maxHandoffChars - 24)) + "\n…\n</session_handoff>"
    }

    // MARK: - Persistent Per-Dump RE Memory

    static func extractActiveDumpIDs(from messages: [LCAgentMessage], limit: Int = 3) -> [String] {
        var found: [String] = []
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\"(),;"))
        func record(_ raw: String) {
            let t = raw.trimmingCharacters(in: trimSet)
            if isSafeSingleComponent(t) && !found.contains(t) { found.append(t) }
        }
        for message in messages.reversed() {
            for block in message.blocks.reversed() {
                switch block {
                case .toolUse(let call):
                    let args = call.decodedArguments() ?? [:]
                    for k in ["dump_id", "new_dump_id", "old_dump_id"] { if let id = args[k]?.stringValue { record(id) } }
                case .toolResult(let payload):
                    for id in extractCaptures(dumpIdRegex, in: payload.content) { record(id) }
                case .text(let text):
                    for id in extractCaptures(#"dumpId=([A-Za-z0-9._-]{4,80})"#, in: text) { record(id) }
                case .thinking, .providerReasoning, .image: break
                }
                if found.count >= limit { return found }
            }
        }
        return found
    }

    static func loadDumpREMemorySummary(forActiveDumpIDs dumpIDs: [String], maxChars: Int = maxREMemorySummaryChars) -> String? {
        guard !dumpIDs.isEmpty else { return nil }
        let fm = FileManager.default
        var parts: [String] = []
        for dumpId in dumpIDs where isSafeSingleComponent(dumpId) {
            let dumpDir = LCPath.dumpsPath.appendingPathComponent(dumpId, isDirectory: true)
            let notesDir = dumpDir.appendingPathComponent("notes", isDirectory: true)
            guard fm.fileExists(atPath: notesDir.path), isInside(notesDir, parent: dumpDir) else { continue }
            var sectionLines: [String] = []
            let bmURL = notesDir.appendingPathComponent("re_bookmarks.json")
            if fm.fileExists(atPath: bmURL.path), isSafeFile(bmURL, inside: dumpDir),
               let data = try? Data(contentsOf: bmURL), let bookmarks = try? JSONDecoder().decode([LCREBookmark].self, from: data), !bookmarks.isEmpty {
                let rows = bookmarks.suffix(8).map { bm in
                    "  - " + [bm.label, bm.vmaddr.map { "vmaddr=\($0)" }, bm.fileOffset.map { "off=\($0)" }, bm.symbol, bm.note.map { String($0.prefix(60)) }]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " | ")
                }
                sectionLines.append("Bookmarks (\(bookmarks.count)):\n" + rows.joined(separator: "\n"))
            }
            let findingsURL = notesDir.appendingPathComponent("findings.md")
            if fm.fileExists(atPath: findingsURL.path), isSafeFile(findingsURL, inside: dumpDir),
               let findings = try? String(contentsOf: findingsURL, encoding: .utf8) {
                let trimmed = findings.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    sectionLines.append("Findings:\n" + (trimmed.count > 700 ? "…\n" + String(trimmed.suffix(700)) : trimmed))
                }
            }
            if !sectionLines.isEmpty { parts.append("Dump '\(dumpId)' RE Memory:\n" + sectionLines.joined(separator: "\n")) }
        }
        guard !parts.isEmpty else { return nil }
        let combined = "Persistent Reverse-Engineering Memory:\n" + parts.joined(separator: "\n\n")
        return combined.count <= maxChars ? combined : String(combined.prefix(maxChars - 2)) + "\n…"
    }

    @discardableResult
    static func mergeBookmarksForDump(dumpId: String, noteContent: String, explicitBookmarks: [LCJSONValue]? = nil) -> Int {
        guard isSafeSingleComponent(dumpId) else { return 0 }
        let dumpDir = LCPath.dumpsPath.appendingPathComponent(dumpId, isDirectory: true)
        let fm = FileManager.default
        guard fm.fileExists(atPath: dumpDir.path) else { return 0 }

        let nowISO = ISO8601DateFormatter().string(from: Date())
        var incoming: [LCREBookmark] = (explicitBookmarks ?? []).compactMap { item in
            guard let obj = item.objectValue else { return nil }
            let label = (obj["label"]?.stringValue ?? obj["symbol"]?.stringValue ?? obj["vmaddr"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { return nil }
            return LCREBookmark(
                label: String(label.prefix(96)), vmaddr: obj["vmaddr"]?.stringValue,
                fileOffset: obj["file_offset"]?.stringValue ?? obj["fileOffset"]?.stringValue,
                symbol: obj["symbol"]?.stringValue, machOUUID: obj["macho_uuid"]?.stringValue ?? obj["machOUUID"]?.stringValue,
                note: obj["note"]?.stringValue, updatedAt: nowISO
            )
        }
        let primaryUUID = extractCaptures(uuidRegex, in: noteContent).first
        for rawLine in noteContent.components(separatedBy: .newlines) where incoming.count < 24 {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let vmaddr = extractCaptures(#"(0x1[0-9a-fA-F]{5,12})"#, in: line).first else { continue }
            let off = extractCaptures(#"(?:offset|off|file_offset)[=:\s]+(0x[0-9a-fA-F]+)"#, in: line).first
            let cleanLabel = String(line.replacingOccurrences(of: #"^[-*#\s]+"#, with: "", options: .regularExpression).prefix(80))
            incoming.append(LCREBookmark(label: cleanLabel.isEmpty ? vmaddr : cleanLabel, vmaddr: vmaddr, fileOffset: off, symbol: nil, machOUUID: primaryUUID, note: nil, updatedAt: nowISO))
        }
        guard !incoming.isEmpty else { return 0 }

        let notesDir = dumpDir.appendingPathComponent("notes", isDirectory: true)
        try? fm.createDirectory(at: notesDir, withIntermediateDirectories: true)
        guard isInside(notesDir, parent: dumpDir) else { return 0 }
        let bmURL = notesDir.appendingPathComponent("re_bookmarks.json")
        var existing: [LCREBookmark] = (fm.fileExists(atPath: bmURL.path) && isSafeFile(bmURL, inside: dumpDir))
            ? ((try? Data(contentsOf: bmURL)).flatMap { try? JSONDecoder().decode([LCREBookmark].self, from: $0) } ?? [])
            : []
        for bm in incoming {
            existing.removeAll { ($0.vmaddr != nil && $0.vmaddr == bm.vmaddr) || $0.label.caseInsensitiveCompare(bm.label) == .orderedSame }
            existing.append(bm)
        }
        if existing.count > 100 { existing = Array(existing.suffix(100)) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let encoded = try? encoder.encode(existing), (try? encoded.write(to: bmURL, options: .atomic)) != nil else { return 0 }
        return incoming.count
    }

    // MARK: - Helpers

    static func estimateTokenCount(_ messages: [LCAgentMessage]) -> Int {
        var chars = 0
        for msg in messages {
            for block in msg.blocks {
                switch block {
                case .text(let t), .thinking(let t): chars += t.count
                case .providerReasoning(_, let text, _, _): chars += text?.count ?? 0
                case .toolUse(let c): chars += c.name.count + c.inputJSON.count + 24
                case .toolResult(let r): chars += estimateToolResultChars(r)
                case .image(_, _, let caption): chars += 4_800 + (caption?.count ?? 0)
                }
            }
        }
        return max(1, chars / 4)
    }

    private static func estimateToolResultChars(_ r: LCAgentToolResultPayload) -> Int { r.name.count + r.content.count + 24 + (r.imageBase64 != nil ? 6_000 : 0) }
    private static func isToolResultTurn(_ message: LCAgentMessage) -> Bool {
        if message.role == .tool { return true }
        if message.role == .user {
            return message.blocks.contains { block in
                if case .toolResult = block { return true }
                return false
            }
        }
        return false
    }

    private static func groupAtomicTurns(_ messages: [LCAgentMessage]) -> [[LCAgentMessage]] {
        var groups: [[LCAgentMessage]] = [], idx = 0
        while idx < messages.count {
            let msg = messages[idx]
            let hasToolUse = msg.blocks.contains { if case .toolUse = $0 { return true }; return false }
            if msg.role == .assistant, hasToolUse {
                var group: [LCAgentMessage] = [msg]
                var nextIdx = idx + 1
                while nextIdx < messages.count, isToolResultTurn(messages[nextIdx]) {
                    group.append(messages[nextIdx])
                    nextIdx += 1
                }
                groups.append(group)
                idx = nextIdx
            } else {
                groups.append([msg])
                idx += 1
            }
        }
        return groups
    }
    private static func firstNonEmptyLine(of text: String) -> String { text.split(separator: "\n", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty }) ?? "" }
    private static func extractBundleAndDumpIDs(from text: String) -> [String] { extractCaptures(bundleIdRegex, in: text).map { "bundle:\($0)" } + extractCaptures(dumpIdRegex, in: text).map { "dump:\($0)" } }
    private static func extractCaptures(_ pattern: String, in text: String) -> [String] {
        guard !text.isEmpty, let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var results: [String] = []
        for match in regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) where match.numberOfRanges > 1 {
            if let r = Range(match.range(at: 1), in: text) { results.append(String(text[r])) }
            if results.count >= 16 { break }
        }
        return results
    }
    private static func isSafeSingleComponent(_ v: String) -> Bool { !v.isEmpty && v != "." && v != ".." && !v.contains("/") && !v.contains("\\") && !v.contains("\0") }
    private static func isInside(_ child: URL, parent: URL) -> Bool {
        let root = parent.resolvingSymlinksInPath().standardizedFileURL.path
        return child.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
    private static func isSafeFile(_ file: URL, inside parent: URL) -> Bool {
        isInside(file, parent: parent) && (try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])).map { $0.isSymbolicLink != true && $0.isRegularFile == true } == true
    }
}
