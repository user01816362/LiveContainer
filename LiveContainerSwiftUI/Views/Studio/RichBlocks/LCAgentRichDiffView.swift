//
//  LCAgentRichDiffView.swift
//  LiveContainerSwiftUI
//
//  Rich unified diff viewer with exact dual old/new line-number gutters parsed
//  from `@@ -oldStart,oldCount +newStart,newCount @@` hunks, extension-inferred
//  syntax highlighting, 5-bar visual change meter, Copy Diff, and 1-tap
//  "Open in Builder" via EnvironmentValues.lcAgentOpenFileInBuilder.
//

import Foundation
import SwiftUI
import UIKit

// MARK: - Unified Diff Parser & Model

nonisolated struct LCAgentRichDiffRow: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case fileHeader
        case hunkHeader
        case addition
        case deletion
        case context
        case meta
    }

    let id: Int
    let kind: Kind
    let oldLineNumber: Int?
    let newLineNumber: Int?
    let prefix: String
    let content: String
    let rawLine: String
}

nonisolated struct LCAgentParsedUnifiedDiff: Equatable, Sendable {
    let resolvedFilePath: String?
    let inferredLanguage: String?
    let additions: Int
    let deletions: Int
    let rows: [LCAgentRichDiffRow]
    let maxLineNumber: Int
    let omittedLineCount: Int

    init(
        resolvedFilePath: String?,
        inferredLanguage: String?,
        additions: Int,
        deletions: Int,
        rows: [LCAgentRichDiffRow],
        maxLineNumber: Int,
        omittedLineCount: Int = 0
    ) {
        self.resolvedFilePath = resolvedFilePath
        self.inferredLanguage = inferredLanguage
        self.additions = additions
        self.deletions = deletions
        self.rows = rows
        self.maxLineNumber = maxLineNumber
        self.omittedLineCount = omittedLineCount
    }

    var isEmpty: Bool {
        rows.isEmpty
    }
}

nonisolated enum LCAgentUnifiedDiffParser {
    static let maxRows = 1_200
    static let maxLineDisplayChars = 2_000
    static let maxHighlightLineChars = 1_000

    private nonisolated static let hunkHeaderRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"@@\s*-(\d+)(?:,\d+)?\s+\+(\d+)(?:,\d+)?\s*@@"#
    )

    private nonisolated static func clampDisplayLine(_ sub: Substring) -> String {
        let probe = sub.prefix(maxLineDisplayChars + 1)
        if probe.count <= maxLineDisplayChars {
            return String(probe)
        }
        return String(probe.prefix(maxLineDisplayChars)) + "…"
    }

    nonisolated static func parse(
        _ unifiedDiff: String,
        explicitFilePath: String? = nil
    ) -> LCAgentParsedUnifiedDiff {
        let normalized = unifiedDiff
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.split(separator: "\n", omittingEmptySubsequences: false)

        var inferredPlusPath: String? = nil
        var inferredMinusPath: String? = nil
        var inferredGitPath: String? = nil

        for raw in rawLines.prefix(24) {
            let line = String(raw.prefix(1_024))
            if line.hasPrefix("+++ ") {
                let candidate = cleanDiffPath(String(line.dropFirst(4)))
                if let candidate { inferredPlusPath = candidate }
            } else if line.hasPrefix("--- ") {
                let candidate = cleanDiffPath(String(line.dropFirst(4)))
                if let candidate { inferredMinusPath = candidate }
            } else if line.hasPrefix("diff --git ") {
                let parts = line.split(separator: " ")
                if parts.count >= 4 {
                    inferredGitPath = cleanDiffPath(String(parts[3]))
                }
            }
        }

        let resolvedPath = LCAgentDisplayHelpers.nonEmpty(explicitFilePath)
            ?? inferredPlusPath
            ?? inferredGitPath
            ?? inferredMinusPath

        let inferredLang = resolvedPath.flatMap { inferLanguage(fromFilePath: $0) }

        var rows: [LCAgentRichDiffRow] = []
        rows.reserveCapacity(min(rawLines.count, maxRows))

        var oldLine: Int? = nil
        var newLine: Int? = nil
        var additions = 0
        var deletions = 0
        var maxLineNum = 0
        var omittedLineCount = 0

        let hasExplicitHunks = rawLines.prefix(maxRows).contains { $0.hasPrefix("@@") }

        for (idx, rawSub) in rawLines.enumerated() {
            if rows.count >= maxRows {
                let remaining = rawLines.count - idx
                let trailingEmpty = (rawLines.last?.isEmpty == true) ? 1 : 0
                omittedLineCount = max(0, remaining - trailingEmpty)
                break
            }

            if rawSub.hasPrefix("@@") {
                let clamped = clampDisplayLine(rawSub)
                if let starts = parseHunkStarts(String(rawSub.prefix(256))) {
                    oldLine = starts.oldStart
                    newLine = starts.newStart
                }
                rows.append(LCAgentRichDiffRow(
                    id: idx,
                    kind: .hunkHeader,
                    oldLineNumber: nil,
                    newLineNumber: nil,
                    prefix: "",
                    content: clamped,
                    rawLine: clamped
                ))
                continue
            }

            if rawSub.hasPrefix("diff ") || rawSub.hasPrefix("index ") || rawSub.hasPrefix("--- ") || rawSub.hasPrefix("+++ ") || rawSub.hasPrefix("new file mode") || rawSub.hasPrefix("deleted file mode") {
                let clamped = clampDisplayLine(rawSub)
                rows.append(LCAgentRichDiffRow(
                    id: idx,
                    kind: .fileHeader,
                    oldLineNumber: nil,
                    newLineNumber: nil,
                    prefix: "",
                    content: clamped,
                    rawLine: clamped
                ))
                continue
            }

            if rawSub.hasPrefix("\\ No newline") {
                let clamped = clampDisplayLine(rawSub)
                rows.append(LCAgentRichDiffRow(
                    id: idx,
                    kind: .meta,
                    oldLineNumber: nil,
                    newLineNumber: nil,
                    prefix: "",
                    content: clamped,
                    rawLine: clamped
                ))
                continue
            }

            // Initialize fallback numbering for hunkless diff snippets.
            if !hasExplicitHunks && oldLine == nil && newLine == nil {
                oldLine = 1
                newLine = 1
            }

            if rawSub.hasPrefix("+") {
                let currentNew = newLine
                if let n = currentNew {
                    maxLineNum = max(maxLineNum, n)
                    newLine = n + 1
                }
                additions += 1
                rows.append(LCAgentRichDiffRow(
                    id: idx,
                    kind: .addition,
                    oldLineNumber: nil,
                    newLineNumber: currentNew,
                    prefix: "+",
                    content: clampDisplayLine(rawSub.dropFirst()),
                    rawLine: clampDisplayLine(rawSub)
                ))
            } else if rawSub.hasPrefix("-") {
                let currentOld = oldLine
                if let o = currentOld {
                    maxLineNum = max(maxLineNum, o)
                    oldLine = o + 1
                }
                deletions += 1
                rows.append(LCAgentRichDiffRow(
                    id: idx,
                    kind: .deletion,
                    oldLineNumber: currentOld,
                    newLineNumber: nil,
                    prefix: "-",
                    content: clampDisplayLine(rawSub.dropFirst()),
                    rawLine: clampDisplayLine(rawSub)
                ))
            } else {
                // Skip trailing empty line after final newline
                if idx == rawLines.count - 1 && rawSub.isEmpty {
                    continue
                }
                let currentOld = oldLine
                let currentNew = newLine
                if let o = currentOld {
                    maxLineNum = max(maxLineNum, o)
                    oldLine = o + 1
                }
                if let n = currentNew {
                    maxLineNum = max(maxLineNum, n)
                    newLine = n + 1
                }
                let bodySub = rawSub.hasPrefix(" ") ? rawSub.dropFirst() : rawSub
                rows.append(LCAgentRichDiffRow(
                    id: idx,
                    kind: .context,
                    oldLineNumber: currentOld,
                    newLineNumber: currentNew,
                    prefix: " ",
                    content: clampDisplayLine(bodySub),
                    rawLine: clampDisplayLine(rawSub)
                ))
            }
        }

        return LCAgentParsedUnifiedDiff(
            resolvedFilePath: resolvedPath,
            inferredLanguage: inferredLang,
            additions: additions,
            deletions: deletions,
            rows: rows,
            maxLineNumber: maxLineNum,
            omittedLineCount: omittedLineCount
        )
    }

    /// Parses `@@ -oldStart[,oldCount] +newStart[,newCount] @@`.
    nonisolated static func parseHunkStarts(_ header: String) -> (oldStart: Int, newStart: Int)? {
        guard let regex = Self.hunkHeaderRegex else { return nil }
        let nsHeader = header as NSString
        guard let match = regex.firstMatch(in: header, range: NSRange(location: 0, length: nsHeader.length)),
              match.numberOfRanges >= 3,
              let oldStart = Int(nsHeader.substring(with: match.range(at: 1))),
              let newStart = Int(nsHeader.substring(with: match.range(at: 2))) else {
            return nil
        }
        return (oldStart, newStart)
    }

    /// Extracts an embedded fenced ` ```diff ` (or ` ```patch `) block from tool output.
    nonisolated static func extractEmbeddedDiff(from text: String) -> (diff: String, summaryText: String)? {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var startFenceIndex: Int? = nil
        var endFenceIndex: Int? = nil

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if startFenceIndex == nil {
                if trimmed.hasPrefix("```") {
                    let lang = trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).lowercased()
                    if lang == "diff" || lang == "patch" {
                        startFenceIndex = idx
                    }
                }
            } else if trimmed == "```" {
                endFenceIndex = idx
                break
            }
        }

        guard let start = startFenceIndex else { return nil }
        let bodyStart = start + 1
        let bodyEnd = endFenceIndex ?? lines.count
        guard bodyStart <= bodyEnd else { return nil }

        let diffBody = lines[bodyStart..<bodyEnd].joined(separator: "\n")
        guard !diffBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        var remainingLines: [String] = []
        if start > 0 {
            remainingLines.append(contentsOf: lines[0..<start])
        }
        if let end = endFenceIndex, end + 1 < lines.count {
            remainingLines.append(contentsOf: lines[(end + 1)...])
        }
        let summary = remainingLines
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        return (diffBody, summary)
    }

    /// Extracts `path` or `file_path` from JSON tool arguments string.
    nonisolated static func extractFilePath(fromArgumentsJSON argumentsJSON: String) -> String? {
        guard !argumentsJSON.isEmpty,
              let data = argumentsJSON.data(using: .utf8),
              let value = try? JSONDecoder().decode(LCJSONValue.self, from: data),
              case .object(let args) = value else {
            return nil
        }
        if case .string(let path) = args["path"], !path.isEmpty {
            return path
        }
        if case .string(let filePath) = args["file_path"], !filePath.isEmpty {
            return filePath
        }
        return nil
    }

    nonisolated static func inferLanguage(fromFilePath path: String) -> String? {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "m", "mm", "h": return "objc"
        case "c": return "c"
        case "cpp", "cc", "cxx", "hpp": return "cpp"
        case "py": return "python"
        case "js", "mjs", "cjs": return "javascript"
        case "jsx": return "jsx"
        case "ts": return "typescript"
        case "tsx": return "tsx"
        case "json", "jsonc": return "json"
        case "sh", "bash", "zsh": return "sh"
        case "yml", "yaml": return "yaml"
        case "toml": return "toml"
        case "rb": return "ruby"
        case "plist", "xml", "svg", "html": return "xml"
        case "css": return "css"
        case "md", "markdown": return "markdown"
        default: return ext.isEmpty ? nil : ext
        }
    }

    private nonisolated static func cleanDiffPath(_ raw: String) -> String? {
        // Strip optional timestamp after tab in unified diff headers (`+++ b/Foo.swift\t2026-...`).
        let withoutTab = raw.split(separator: "\t", maxSplits: 1).first.map(String.init) ?? raw
        var cleaned = withoutTab.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("\"") && cleaned.hasSuffix("\"") && cleaned.count >= 2 {
            cleaned = String(cleaned.dropFirst().dropLast())
        }
        guard !cleaned.isEmpty, cleaned != "/dev/null" else { return nil }
        if cleaned.hasPrefix("a/") || cleaned.hasPrefix("b/") {
            cleaned = String(cleaned.dropFirst(2))
        }
        return cleaned.isEmpty ? nil : cleaned
    }
}

// MARK: - 5-Bar Visual Change Meter

struct LCAgentRichDiffChangeMeter: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        let segments = 5
        let counts = segmentCounts(segments: segments)

        HStack(spacing: 2) {
            ForEach(0..<counts.green, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.green)
                    .frame(width: 5, height: 6)
            }
            ForEach(0..<counts.red, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.red)
                    .frame(width: 5, height: 6)
            }
            ForEach(0..<counts.neutral, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.28))
                    .frame(width: 5, height: 6)
            }
        }
        .accessibilityHidden(true)
    }

    private func segmentCounts(segments: Int) -> (green: Int, red: Int, neutral: Int) {
        let posAdd = max(0, additions)
        let posDel = max(0, deletions)
        if posAdd == 0 && posDel == 0 {
            return (0, 0, segments)
        }
        if posAdd == 0 {
            return (0, segments, 0)
        }
        if posDel == 0 {
            return (segments, 0, 0)
        }
        let ratio = Double(posAdd) / Double(posAdd + posDel)
        let rounded = (ratio * Double(segments)).rounded()
        let rawGreen = rounded.isFinite ? Int(max(0, min(Double(segments), rounded))) : 1
        let green = min(segments - 1, max(1, rawGreen))
        let red = max(1, segments - green)
        let neutral = max(0, segments - green - red)
        return (green, red, neutral)
    }
}

// MARK: - Rich Unified Diff View

struct LCAgentRichDiffView: View {
    let unifiedDiff: String
    var filePath: String? = nil
    var isClosed: Bool = true
    var showsHeader: Bool = true
    var collapseThreshold: Int = 90
    var collapsedPreviewCount: Int = 55
    var onOpenInBuilder: ((String) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.lcAgentOpenFileInBuilder) private var envOpenFileInBuilder

    @State private var showAllLines = false
    @State private var copyTick = 0
    @State private var copiedDiff = false
    @State private var highlightedLines: [Int: AttributedString] = [:]
    @State private var highlightedKey: String = ""
    @State private var scrollViewportWidth: CGFloat = 0

    private static func stableContentFingerprint(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        let utf8 = text.utf8
        let count = utf8.count
        hash ^= UInt64(bitPattern: Int64(count))
        hash &*= 1_099_511_628_211

        if count <= 65_536 {
            for byte in utf8 {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
        } else {
            for byte in utf8.prefix(4_096) {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            let midOffset = count / 2
            let midStart = utf8.index(utf8.startIndex, offsetBy: midOffset)
            let midEnd = utf8.index(midStart, offsetBy: min(4_096, count - midOffset))
            for byte in utf8[midStart..<midEnd] {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            for byte in utf8.suffix(4_096) {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
        }
        return hash
    }

    private var highlightTaskKey: String {
        "\(filePath ?? "")|\(unifiedDiff.utf8.count)|\(Self.stableContentFingerprint(unifiedDiff))|\(isClosed)|\(showAllLines)"
    }

    var body: some View {
        let parsed = LCAgentUnifiedDiffParser.parse(unifiedDiff, explicitFilePath: filePath)
        let effectiveOpenAction = onOpenInBuilder ?? envOpenFileInBuilder
        let visibleRows = (showAllLines || parsed.rows.count <= collapseThreshold)
            ? parsed.rows
            : Array(parsed.rows.prefix(collapsedPreviewCount))
        let hiddenCount = max(0, parsed.rows.count - visibleRows.count)
        let gutterDigits = max(2, String(max(1, parsed.maxLineNumber)).count)
        let gutterWidth = CGFloat(gutterDigits) * 7.5 + 8

        VStack(alignment: .leading, spacing: 0) {
            if showsHeader {
                diffHeaderBar(
                    parsed: parsed,
                    openAction: effectiveOpenAction
                )
                Divider()
            }

            ScrollView(.horizontal) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(visibleRows) { row in
                        diffRowView(row: row, gutterWidth: gutterWidth)
                    }
                }
                .frame(minWidth: scrollViewportWidth, alignment: .leading)
                .padding(.vertical, 4)
            }
            .scrollIndicators(.visible)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                scrollViewportWidth = newWidth
            }
            .textSelection(.enabled)

            if hiddenCount > 0 {
                Divider()
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        showAllLines = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.down.circle.fill")
                            .font(.caption)
                        Text("Show \(hiddenCount) more diff \(hiddenCount == 1 ? "line" : "lines")")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Color.accentColor)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else if showAllLines && parsed.rows.count > collapseThreshold {
                Divider()
                Button {
                    withAnimation(.snappy(duration: 0.2)) {
                        showAllLines = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.up.circle")
                            .font(.caption)
                        Text("Collapse preview")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if parsed.omittedLineCount > 0 {
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: "ellipsis.circle")
                        .font(.caption2.weight(.semibold))
                    Text("\(parsed.omittedLineCount.formatted()) additional diff \(parsed.omittedLineCount == 1 ? "line" : "lines") omitted (display capped at \(LCAgentUnifiedDiffParser.maxRows.formatted()) lines)")
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.primary.opacity(0.035))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: showsHeader ? 14 : 10, style: .continuous))
        .background {
            RoundedRectangle(cornerRadius: showsHeader ? 14 : 10, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: showsHeader ? 14 : 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        }
        .task(id: highlightTaskKey) {
            let currentKey = highlightTaskKey
            if highlightedKey == currentKey && !highlightedLines.isEmpty {
                return
            }
            if !isClosed {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            let diffSnapshot = unifiedDiff
            let pathSnapshot = filePath
            let expandAll = showAllLines
            let threshold = collapseThreshold
            let previewCount = collapsedPreviewCount

            let computed: [Int: AttributedString] = await Task.detached(priority: .userInitiated) {
                let reparsed = LCAgentUnifiedDiffParser.parse(diffSnapshot, explicitFilePath: pathSnapshot)
                let rowsToColor = (expandAll || reparsed.rows.count <= threshold)
                    ? reparsed.rows
                    : Array(reparsed.rows.prefix(previewCount))
                guard rowsToColor.count <= 600 else { return [:] }
                var map: [Int: AttributedString] = [:]
                map.reserveCapacity(rowsToColor.count)
                for row in rowsToColor {
                    switch row.kind {
                    case .addition, .deletion, .context:
                        if !row.content.isEmpty && row.content.count <= LCAgentUnifiedDiffParser.maxHighlightLineChars {
                            map[row.id] = LCAgentCodeSyntaxHighlighter.highlight(row.content, language: reparsed.inferredLanguage)
                        }
                    default:
                        break
                    }
                }
                return map
            }.value

            guard !Task.isCancelled else { return }
            highlightedLines = computed
            highlightedKey = currentKey
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copiedDiff = false
        }
    }

    private func diffHeaderBar(
        parsed: LCAgentParsedUnifiedDiff,
        openAction: ((String) -> Void)?
    ) -> some View {
        let displayFileName = parsed.resolvedFilePath.map { LCAgentDisplayHelpers.fileDisplayName(for: $0) } ?? "DIFF"
        let addColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)
        let delColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "doc.badge.gearshape")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(displayFileName)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background {
                    Capsule()
                        .fill(Color.primary.opacity(0.06))
                }

                if !isClosed {
                    ProgressView()
                        .controlSize(.mini)
                }

                Spacer(minLength: 4)

                HStack(spacing: 5) {
                    Text("+\(parsed.additions)")
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .foregroundStyle(addColor)
                    Text("-\(parsed.deletions)")
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .foregroundStyle(delColor)
                    LCAgentRichDiffChangeMeter(
                        additions: parsed.additions,
                        deletions: parsed.deletions
                    )
                }
                .fixedSize()
            }

            HStack(spacing: 6) {
                if let resolvedPath = parsed.resolvedFilePath, resolvedPath.contains("/") {
                    Text(resolvedPath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Button {
                    UIPasteboard.general.string = unifiedDiff
                    copiedDiff = true
                    copyTick += 1
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copiedDiff ? "checkmark" : "doc.on.doc")
                            .font(.caption2.weight(.semibold))
                        Text(copiedDiff ? "Copied" : "Copy Diff")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(copiedDiff ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background {
                        Capsule()
                            .fill(Color.primary.opacity(0.05))
                    }
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: copyTick)
                .accessibilityLabel(copiedDiff ? "Diff copied" : "Copy unified diff")

                if let resolvedPath = parsed.resolvedFilePath, let openAction {
                    Button {
                        openAction(resolvedPath)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "hammer.fill")
                                .font(.caption2.weight(.semibold))
                            Text("Open in Builder")
                                .font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background {
                            Capsule()
                                .fill(Color.accentColor.opacity(colorScheme == .light ? 0.12 : 0.20))
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open \(displayFileName) in Builder")
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.primary.opacity(0.035))
    }

    @ViewBuilder
    private func diffRowView(row: LCAgentRichDiffRow, gutterWidth: CGFloat) -> some View {
        switch row.kind {
        case .hunkHeader:
            Text(row.content)
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(.tint)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 3.5)
                .background(Color.accentColor.opacity(colorScheme == .light ? 0.09 : 0.15))

        case .fileHeader, .meta:
            Text(row.content)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 2)

        case .addition, .deletion, .context:
            let rowBg: Color = switch row.kind {
            case .addition:
                Color.green.opacity(colorScheme == .light ? 0.13 : 0.18)
            case .deletion:
                Color.red.opacity(colorScheme == .light ? 0.13 : 0.18)
            default:
                .clear
            }

            let gutterBg: Color = switch row.kind {
            case .addition:
                Color.green.opacity(colorScheme == .light ? 0.20 : 0.26)
            case .deletion:
                Color.red.opacity(colorScheme == .light ? 0.20 : 0.26)
            default:
                Color.primary.opacity(0.03)
            }

            let signColor: Color = switch row.kind {
            case .addition:
                LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)
            case .deletion:
                LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme)
            default:
                .secondary.opacity(0.6)
            }

            HStack(alignment: .firstTextBaseline, spacing: 0) {
                // Dual old / new line-number gutters
                HStack(spacing: 0) {
                    Text(row.oldLineNumber.map(String.init) ?? "")
                        .frame(width: gutterWidth, alignment: .trailing)
                        .padding(.trailing, 4)

                    Text(row.newLineNumber.map(String.init) ?? "")
                        .frame(width: gutterWidth, alignment: .trailing)
                        .padding(.trailing, 6)
                }
                .font(.system(size: 10, weight: .regular, design: .monospaced).monospacedDigit())
                .foregroundStyle(.secondary.opacity(0.85))
                .padding(.vertical, 2)
                .background(gutterBg)

                Text(row.prefix)
                    .font(.caption2.monospaced().weight(.bold))
                    .foregroundStyle(signColor)
                    .frame(width: 14, alignment: .center)

                Group {
                    if let colored = highlightedLines[row.id] {
                        Text(colored)
                    } else {
                        Text(row.content.isEmpty ? " " : row.content)
                    }
                }
                .font(.caption2.monospaced())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.trailing, 12)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowBg)
        }
    }
}
