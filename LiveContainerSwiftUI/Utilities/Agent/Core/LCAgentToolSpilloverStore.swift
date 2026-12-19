//
//  LCAgentToolSpilloverStore.swift
//  LiveContainerSwiftUI
//
//  Thread-safe spillover store that persists oversized tool outputs (>16 KB)
//  under <agentSessionsDir>/spill/<spillId>.txt with bounded retention and exposes
//  the `read_tool_output` pagination & search tool for zero-data-loss recall.
//

import Foundation

actor LCAgentToolSpilloverStore {
    static let shared = LCAgentToolSpilloverStore()

    static let spillThresholdChars = 16_384
    static let headPreviewChars = 6_500
    static let tailPreviewChars = 2_500
    static let maxSpillFiles = 100
    static let maxSpillAgeSeconds: TimeInterval = 7 * 24 * 60 * 60
    private static let maxReadOutputChars = 15_500

    private static var spillDirectoryURL: URL {
        LCPath.agentDataPath
            .appendingPathComponent("sessions", isDirectory: true)
            .appendingPathComponent("spill", isDirectory: true)
    }

    // MARK: - Tool Definition

    static let toolDefinition = LCAgentToolDefinition(
        name: "read_tool_output",
        description: "Read or search a spilled full tool output saved to disk by spill_id, with 1-based line pagination and optional case-insensitive substring filtering.",
        inputSchema: [
            "type": .string("object"),
            "properties": .object([
                "spill_id": .object(["type": .string("string"), "description": .string("The spill_id from a truncated tool output notice.")]),
                "start_line": .object(["type": .string("integer"), "description": .string("1-based starting line number (default 1).")]),
                "line_count": .object(["type": .string("integer"), "description": .string("Maximum lines or matching lines to return (default 150, max 400).")]),
                "query": .object(["type": .string("string"), "description": .string("Optional case-insensitive substring filter returning matching lines with 1-based line numbers.")])
            ]),
            "required": .array([.string("spill_id")])
        ],
        executionMode: .parallelReadOnly,
        group: .core,
        deferLoading: false
    )

    static func execute(toolCall: LCAgentToolCall) async -> LCAgentToolExecutionOutcome {
        await shared.readToolOutput(args: toolCall.decodedArguments() ?? [:])
    }

    // MARK: - Spillover Persistence

    func spillIfNeeded(toolName: String, content: String) -> String {
        guard toolName != "read_tool_output", content.count > Self.spillThresholdChars else {
            return content
        }

        let spillId = makeSpillId(for: toolName)
        let dir = Self.spillDirectoryURL
        let fm = FileManager.default

        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try content.write(to: dir.appendingPathComponent("\(spillId).txt"), atomically: true, encoding: .utf8)
            pruneOldSpillFiles(in: dir)
        } catch {
            let head = sliceHead(content, maxChars: Self.headPreviewChars)
            let tail = sliceTail(content, maxChars: Self.tailPreviewChars)
            return "\(head)\n\n… [Output truncated (\(content.count) chars); spill write failed: \(error.localizedDescription)] …\n\n\(tail)"
        }

        let totalChars = content.count
        let totalLines = countLines(in: content)
        let head = sliceHead(content, maxChars: Self.headPreviewChars)
        let tail = sliceTail(content, maxChars: Self.tailPreviewChars)
        let notice = "[Full output (\(totalChars) chars, \(totalLines) lines) spilled to spill_id='\(spillId)'. Call read_tool_output(spill_id: \"\(spillId)\", start_line: ..., line_count: ..., query: \"...\") to read or search.]"
        return "\(head)\n\n\(notice)\n\n\(tail)"
    }

    // MARK: - Tool Execution (`read_tool_output`)

    func readToolOutput(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard let rawId = args["spill_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'spill_id'.", isError: true)
        }
        guard isSafeSpillId(rawId) else {
            return LCAgentToolExecutionOutcome(content: "Invalid spill_id '\(rawId)'.", isError: true)
        }

        let dir = Self.spillDirectoryURL
        let fileURL = dir.appendingPathComponent("\(rawId).txt")
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            let recent = listRecentSpillIds(in: dir, limit: 8)
            let hint = recent.isEmpty ? "No spill files are stored." : "Recent spill_ids: \(recent.joined(separator: ", "))"
            return LCAgentToolExecutionOutcome(content: "Spill output '\(rawId)' not found. \(hint)", isError: true)
        }

        let canonicalRoot = dir.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalFile = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard canonicalFile.hasPrefix(rootPrefix),
              let values = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
              values.isSymbolicLink != true,
              values.isRegularFile == true else {
            return LCAgentToolExecutionOutcome(content: "Blocked unsafe spill path for '\(rawId)'.", isError: true)
        }

        guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else {
            return LCAgentToolExecutionOutcome(content: "Failed to read UTF-8 content for spill_id '\(rawId)'.", isError: true)
        }

        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        let totalLines = lines.count
        let startLine = max(1, args["start_line"]?.intValue ?? 1)
        let lineCount = min(max(1, args["line_count"]?.intValue ?? 150), 400)
        let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        guard startLine <= totalLines else {
            return LCAgentToolExecutionOutcome(content: "Spill '\(rawId)' has \(totalLines) line(s); start_line=\(startLine) is past EOF.")
        }

        if !query.isEmpty {
            return renderFilteredLines(spillId: rawId, lines: lines, query: query, startLine: startLine, maxMatches: lineCount)
        }

        let endLine = min(totalLines, startLine + lineCount - 1)
        var rendered = ["Spill '\(rawId)' (lines \(startLine)-\(endLine) of \(totalLines), \(text.count) chars):"]
        var charBudget = Self.maxReadOutputChars - 220
        var lastIncluded = startLine - 1

        for lineNo in startLine...endLine {
            let formatted = String(format: "%5d | %@", lineNo, lines[lineNo - 1])
            if rendered.count > 1 && formatted.count + 1 > charBudget { break }
            rendered.append(formatted)
            charBudget -= (formatted.count + 1)
            lastIncluded = lineNo
        }

        if lastIncluded < totalLines {
            rendered.append("… (\(totalLines - lastIncluded) more line(s); call read_tool_output(spill_id: \"\(rawId)\", start_line: \(lastIncluded + 1), line_count: \(lineCount)))")
        }
        return LCAgentToolExecutionOutcome(content: rendered.joined(separator: "\n"))
    }

    // MARK: - Private Helpers

    private func renderFilteredLines(
        spillId: String,
        lines: [String],
        query: String,
        startLine: Int,
        maxMatches: Int
    ) -> LCAgentToolExecutionOutcome {
        var matchingLineNumbers: [Int] = []
        var totalMatches = 0
        for idx in (startLine - 1)..<lines.count where lines[idx].localizedCaseInsensitiveContains(query) {
            totalMatches += 1
            if matchingLineNumbers.count < maxMatches { matchingLineNumbers.append(idx + 1) }
        }
        if matchingLineNumbers.isEmpty {
            return LCAgentToolExecutionOutcome(content: "Spill '\(spillId)': 0 lines matching '\(query)' from line \(startLine) to \(lines.count).")
        }

        var rendered = ["Spill '\(spillId)' search '\(query)' (\(matchingLineNumbers.count) of \(totalMatches) match(es) from line \(startLine)/\(lines.count)):"]
        var charBudget = Self.maxReadOutputChars - 220
        var shownCount = 0
        var lastReturnedLine = 0

        for lineNo in matchingLineNumbers {
            let formatted = String(format: "%5d | %@", lineNo, lines[lineNo - 1])
            if rendered.count > 1 && formatted.count + 1 > charBudget { break }
            rendered.append(formatted)
            charBudget -= (formatted.count + 1)
            shownCount += 1
            lastReturnedLine = lineNo
        }

        if shownCount < totalMatches {
            rendered.append("… (\(totalMatches - shownCount) more match(es); call read_tool_output(spill_id: \"\(spillId)\", start_line: \(lastReturnedLine + 1), query: \"\(query)\"))")
        }
        return LCAgentToolExecutionOutcome(content: rendered.joined(separator: "\n"))
    }

    private func pruneOldSpillFiles(in dir: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let cutoff = Date().addingTimeInterval(-Self.maxSpillAgeSeconds)
        var entries: [(url: URL, modifiedAt: Date)] = []

        for url in urls where url.pathExtension == "txt" {
            let vals = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard vals?.isRegularFile == true else { continue }
            let modDate = vals?.contentModificationDate ?? .distantPast
            if modDate < cutoff {
                try? fm.removeItem(at: url)
            } else {
                entries.append((url: url, modifiedAt: modDate))
            }
        }

        if entries.count > Self.maxSpillFiles {
            entries.sort { $0.modifiedAt < $1.modifiedAt }
            for item in entries.prefix(entries.count - Self.maxSpillFiles) {
                try? fm.removeItem(at: item.url)
            }
        }
    }

    private func listRecentSpillIds(in dir: URL, limit: Int) -> [String] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls
            .filter { $0.pathExtension == "txt" }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return l > r
            }
            .prefix(limit)
            .map { $0.deletingPathExtension().lastPathComponent }
    }

    private func makeSpillId(for toolName: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = String(toolName.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.prefix(24))
        let prefix = cleaned.isEmpty ? "tool" : cleaned
        return "\(prefix)_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(8).lowercased())"
    }

    private func isSafeSpillId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 96, id != ".", id != "..",
              !id.contains("/"), !id.contains("\\"), !id.contains("\0"), !id.contains("..") else {
            return false
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return id.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private func countLines(in text: String) -> Int {
        text.isEmpty ? 0 : text.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
    }

    private func sliceHead(_ text: String, maxChars: Int) -> String {
        let raw = String(text.prefix(maxChars))
        if let nl = raw.lastIndex(of: "\n"), raw.distance(from: raw.startIndex, to: nl) > (maxChars * 3 / 4) {
            return String(raw[..<nl])
        }
        return raw
    }

    private func sliceTail(_ text: String, maxChars: Int) -> String {
        let raw = String(text.suffix(maxChars))
        if let nl = raw.firstIndex(of: "\n"), raw.distance(from: nl, to: raw.endIndex) > (maxChars * 3 / 4) {
            return String(raw[raw.index(after: nl)...])
        }
        return raw
    }
}
