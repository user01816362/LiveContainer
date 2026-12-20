//
//  LCAgentMarkdownView.swift
//  LiveContainerSwiftUI
//
//  Syntax-highlighted code block card, markdown table view, render cache, and streaming-safe markdown view.
//

import SwiftUI
import UIKit

struct LCAgentCodeBlockView: View {
    let language: String?
    let code: String
    let isClosed: Bool

    @State private var copyTick = 0
    @State private var showCopied = false
    @State private var showLineNumbers = false
    @State private var highlightedCode: AttributedString? = nil
    @State private var highlightedSource: String = ""

    private var languageTitle: String {
        if let language = LCAgentDisplayHelpers.nonEmpty(language) {
            return language.uppercased()
        }
        return "CODE"
    }

    private var lineCount: Int {
        code.isEmpty ? 0 : code.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    private var highlightTaskID: String {
        "\(language ?? "")|\(code.count)|\(isClosed)"
    }

    var body: some View {
        let totalLines = lineCount

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(languageTitle)
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(.primary.opacity(0.82))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background {
                    Capsule()
                        .fill(Color.primary.opacity(0.06))
                }
                .padding(.leading, 10)

                if totalLines > 0 {
                    Text("\(totalLines) \(totalLines == 1 ? "line" : "lines")")
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background {
                            Capsule()
                                .fill(Color.primary.opacity(0.04))
                        }
                }

                if !isClosed {
                    ProgressView()
                        .controlSize(.mini)
                }

                Spacer(minLength: 6)

                Button {
                    withAnimation(.snappy(duration: 0.18)) {
                        showLineNumbers.toggle()
                    }
                } label: {
                    Image(systemName: "list.number")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(showLineNumbers ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                        .frame(minWidth: 36, minHeight: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(showLineNumbers ? "Hide line numbers" : "Show line numbers")

                Button {
                    UIPasteboard.general.string = code
                    copyTick += 1
                    showCopied = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showCopied ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                        Text(showCopied ? "Copied" : "Copy")
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(showCopied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                    .padding(.horizontal, 10)
                    .frame(minWidth: 44, minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: copyTick)
                .accessibilityLabel(showCopied ? "Code copied" : "Copy \(languageTitle) code")
            }
            .background {
                Color.primary.opacity(0.04)
            }

            Divider()

            ScrollView(.horizontal) {
                HStack(alignment: .top, spacing: 0) {
                    if showLineNumbers && totalLines > 0 {
                        let gutterText = (1...totalLines).map(String.init).joined(separator: "\n")
                        Text(gutterText)
                            .font(.footnote.monospaced().monospacedDigit())
                            .foregroundStyle(.secondary.opacity(0.65))
                            .multilineTextAlignment(.trailing)
                            .padding(.vertical, 12)
                            .padding(.leading, 10)
                            .padding(.trailing, 8)
                            .background {
                                Color.primary.opacity(0.03)
                            }
                            .accessibilityHidden(true)

                        Divider()
                    }

                    Group {
                        if let highlightedCode, highlightedSource == code {
                            Text(highlightedCode)
                        } else {
                            Text(code)
                        }
                    }
                    .font(.footnote.monospaced())
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
            }
            .scrollIndicators(.visible)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        }
        .task(id: highlightTaskID) {
            let snapshotCode = code
            let snapshotLanguage = language
            if highlightedSource == snapshotCode && highlightedCode != nil {
                return
            }
            if !isClosed {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            let rendered = await Task.detached(priority: .userInitiated) {
                LCAgentCodeSyntaxHighlighter.highlight(snapshotCode, language: snapshotLanguage)
            }.value
            guard !Task.isCancelled else { return }
            highlightedCode = rendered
            highlightedSource = snapshotCode
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            showCopied = false
        }
    }
}

private struct LCAgentMarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { colIndex, header in
                        LCAgentMarkdownView.inlineMarkdownText(header.isEmpty ? " " : header)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .frame(minWidth: 64, maxWidth: 260, alignment: .leading)
                            .overlay(alignment: .leading) {
                                if colIndex > 0 {
                                    Rectangle()
                                        .fill(Color.primary.opacity(0.10))
                                        .frame(width: 0.5)
                                }
                            }
                    }
                }
                .background {
                    Color.accentColor.opacity(colorScheme == .light ? 0.10 : 0.18)
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    Divider()
                        .gridCellUnsizedAxes(.horizontal)

                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { colIndex, cell in
                            LCAgentMarkdownView.inlineMarkdownText(cell.isEmpty ? " " : cell)
                                .font(.footnote)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .frame(minWidth: 64, maxWidth: 260, alignment: .leading)
                                .overlay(alignment: .leading) {
                                    if colIndex > 0 {
                                        Rectangle()
                                            .fill(Color.primary.opacity(0.08))
                                            .frame(width: 0.5)
                                    }
                                }
                        }
                    }
                    .background {
                        rowIndex.isMultiple(of: 2)
                            ? Color.clear
                            : Color.primary.opacity(colorScheme == .light ? 0.035 : 0.05)
                    }
                }
            }
        }
        .scrollIndicators(.visible)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(uiColor: .tertiarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        }
    }
}

@MainActor
enum LCAgentMarkdownRenderCache {
    private final class BlocksBox: NSObject {
        let blocks: [LCAgentMarkdownBlock]
        init(_ blocks: [LCAgentMarkdownBlock]) {
            self.blocks = blocks
        }
    }

    private final class AttributedBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) {
            self.value = value
        }
    }

    private static let fullMessageCache: NSCache<NSString, BlocksBox> = {
        let cache = NSCache<NSString, BlocksBox>()
        cache.countLimit = 128
        cache.totalCostLimit = 6 * 1024 * 1024
        return cache
    }()

    private static let chunkCache: NSCache<NSString, BlocksBox> = {
        let cache = NSCache<NSString, BlocksBox>()
        cache.countLimit = 512
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private static let inlineCache: NSCache<NSString, AttributedBox> = {
        let cache = NSCache<NSString, AttributedBox>()
        cache.countLimit = 1024
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    // Fast-path incremental prefix memo for monotonic streaming text updates.
    private static var lastStreamingPrefixText: String = ""
    private static var lastStreamingPrefixBlocks: [LCAgentMarkdownBlock] = []

    static func parseBlocks(_ raw: String) -> [LCAgentMarkdownBlock] {
        guard !raw.isEmpty else { return [] }

        let fullKey = raw as NSString
        if let cached = fullMessageCache.object(forKey: fullKey) {
            return cached.blocks
        }

        let normalized: String
        if raw.contains("\r") {
            normalized = raw
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        } else {
            normalized = raw
        }

        var prefixBlocks: [LCAgentMarkdownBlock]
        let tailText: String

        if !lastStreamingPrefixText.isEmpty && normalized.hasPrefix(lastStreamingPrefixText) {
            let suffix = String(normalized.dropFirst(lastStreamingPrefixText.count))
            let split = splitCompletedPrefixAndTail(suffix)
            prefixBlocks = lastStreamingPrefixBlocks
            if !split.completedChunks.isEmpty {
                var nextID = prefixBlocks.count
                for chunk in split.completedChunks {
                    let parsed = cachedChunkBlocks(chunk)
                    for block in parsed {
                        prefixBlocks.append(block.withID(nextID))
                        nextID += 1
                    }
                }
                lastStreamingPrefixText += split.completedPrefix
                lastStreamingPrefixBlocks = prefixBlocks
            } else if !split.completedPrefix.isEmpty {
                lastStreamingPrefixText += split.completedPrefix
            }
            tailText = split.tail
        } else {
            let split = splitCompletedPrefixAndTail(normalized)
            prefixBlocks = []
            var nextID = 0
            for chunk in split.completedChunks {
                let parsed = cachedChunkBlocks(chunk)
                for block in parsed {
                    prefixBlocks.append(block.withID(nextID))
                    nextID += 1
                }
            }
            if !split.completedPrefix.isEmpty {
                lastStreamingPrefixText = split.completedPrefix
                lastStreamingPrefixBlocks = prefixBlocks
            }
            tailText = split.tail
        }

        var result = prefixBlocks
        if !tailText.isEmpty {
            let tailBlocks = cachedChunkBlocks(tailText, storeInCache: false)
            var nextID = result.count
            result.reserveCapacity(result.count + tailBlocks.count)
            for block in tailBlocks {
                result.append(block.withID(nextID))
                nextID += 1
            }
        }

        if raw.utf8.count <= 256_000 {
            fullMessageCache.setObject(BlocksBox(result), forKey: fullKey, cost: raw.utf8.count)
        }
        return result
    }

    static func inlineAttributedString(_ raw: String) -> AttributedString? {
        let key = raw as NSString
        if let cached = inlineCache.object(forKey: key) {
            return cached.value
        }
        guard let parsed = try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else {
            return nil
        }
        if raw.utf8.count <= 32_768 {
            inlineCache.setObject(AttributedBox(parsed), forKey: key, cost: raw.utf8.count)
        }
        return parsed
    }

    private static func cachedChunkBlocks(_ chunk: String, storeInCache: Bool = true) -> [LCAgentMarkdownBlock] {
        let key = chunk as NSString
        if let cached = chunkCache.object(forKey: key) {
            return cached.blocks
        }
        let parsed = LCAgentMarkdownParser.parse(chunk)
        if storeInCache && chunk.utf8.count <= 65_536 {
            chunkCache.setObject(BlocksBox(parsed), forKey: key, cost: chunk.utf8.count)
        }
        return parsed
    }

    /// Splits normalized markdown on newline-terminated blank lines strictly outside
    /// fenced code blocks so completed prefix chunks are independent and cacheable.
    private static func splitCompletedPrefixAndTail(
        _ normalized: String
    ) -> (completedPrefix: String, completedChunks: [String], tail: String) {
        var inCodeFence = false
        var completedChunks: [String] = []
        var chunkStart: String.Index? = nil
        var completedPrefixEnd = normalized.startIndex
        var cursor = normalized.startIndex

        while cursor < normalized.endIndex {
            let lineStart = cursor
            let newlineIndex = normalized[cursor...].firstIndex(of: "\n")
            let lineEnd = newlineIndex ?? normalized.endIndex
            let hasNewline = newlineIndex != nil
            let nextCursor = hasNewline ? normalized.index(after: lineEnd) : normalized.endIndex

            let trimmed = normalized[lineStart..<lineEnd].trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("```") {
                if chunkStart == nil {
                    chunkStart = lineStart
                }
                inCodeFence.toggle()
            } else if !inCodeFence && hasNewline && trimmed.isEmpty {
                if let start = chunkStart {
                    completedChunks.append(String(normalized[start..<lineStart]))
                    chunkStart = nil
                }
                completedPrefixEnd = nextCursor
            } else if !trimmed.isEmpty {
                if chunkStart == nil {
                    chunkStart = lineStart
                }
            }

            cursor = nextCursor
        }

        let completedPrefix = completedPrefixEnd > normalized.startIndex
            ? String(normalized[..<completedPrefixEnd])
            : ""
        let tail = completedPrefixEnd < normalized.endIndex
            ? String(normalized[completedPrefixEnd...])
            : ""
        return (completedPrefix, completedChunks, tail)
    }
}

struct LCAgentMarkdownView: View {
    let text: String

    var body: some View {
        let blocks = LCAgentMarkdownRenderCache.parseBlocks(text)

        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                switch block {
                case .heading(_, let level, let headingText):
                    Self.inlineMarkdownText(headingText)
                        .font(headingFont(for: level))
                        .foregroundStyle(.primary)
                        .padding(.top, level <= 2 ? 4 : 2)
                case .paragraph(_, let bodyText):
                    Self.inlineMarkdownText(bodyText)
                        .font(.body)
                        .foregroundStyle(.primary)
                case .codeBlock(_, let language, let code, let isClosed):
                    codeBlockView(language: language, code: code, isClosed: isClosed)
                case .bulletItem(_, let indent, let itemText):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Self.inlineMarkdownText(itemText)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(indent) * 14)
                case .numberedItem(_, let number, let indent, let itemText):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(number).")
                            .font(.callout.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                        Self.inlineMarkdownText(itemText)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.leading, CGFloat(indent) * 14)
                case .blockquote(_, let quoteText):
                    HStack(alignment: .top, spacing: 10) {
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(Color.accentColor.opacity(0.65))
                            .frame(width: 3)
                        Self.inlineMarkdownText(quoteText)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 2)
                case .table(_, let headers, let rows):
                    LCAgentMarkdownTableView(headers: headers, rows: rows)
                case .thematicBreak:
                    Divider()
                        .padding(.vertical, 4)
                }
            }
        }
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func headingFont(for level: Int) -> Font {
        switch level {
        case 1:
            return .title3.weight(.bold)
        case 2:
            return .headline.weight(.semibold)
        default:
            return .subheadline.weight(.semibold)
        }
    }

    @ViewBuilder
    private func codeBlockView(language: String?, code: String, isClosed: Bool) -> some View {
        let normalized = (language ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch normalized {
        case "chart", "charts":
            LCAgentChartBlockView(rawJSON: code, isClosed: isClosed)
        case "ui", "json-ui", "jsonui":
            LCAgentGenerativeUIBlockView(rawJSON: code, isClosed: isClosed)
        case "svg":
            LCAgentSVGBlockView(svgSource: code, isClosed: isClosed)
        case "html", "htm", "xhtml":
            LCAgentHTMLBlockView(source: code, language: normalized, isClosed: isClosed, defaultToPreview: true)
        case "js", "javascript":
            LCAgentHTMLBlockView(
                source: code,
                language: normalized,
                isClosed: isClosed,
                defaultToPreview: LCAgentHTMLBlockView.shouldDefaultJSPreview(code)
            )
        case "diff", "patch":
            LCAgentRichDiffView(unifiedDiff: code, isClosed: isClosed)
        case "json", "jsonc", "":
            if isClosed && LCAgentChartSpec.canAutoPromoteJSON(code) {
                LCAgentChartBlockView(rawJSON: code, isClosed: isClosed)
            } else if isClosed && LCAgentGenerativeUISpec.canAutoPromoteJSON(code) {
                LCAgentGenerativeUIBlockView(rawJSON: code, isClosed: isClosed)
            } else {
                LCAgentCodeBlockView(language: language, code: code, isClosed: isClosed)
            }
        default:
            LCAgentCodeBlockView(language: language, code: code, isClosed: isClosed)
        }
    }

    fileprivate static func inlineMarkdownText(_ raw: String) -> Text {
        if let parsed = LCAgentMarkdownRenderCache.inlineAttributedString(raw) {
            return Text(parsed)
        }
        return Text(raw)
    }
}
