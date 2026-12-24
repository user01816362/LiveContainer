//
//  LCAgentActivityCards.swift
//  LiveContainerSwiftUI
//
//  Live write preview card, inline unified diff card, and expandable tool call card.
//

import SwiftUI
import UIKit

// MARK: - Live Write Preview Card

/// Displays an in-progress streaming file write with animated numeric line count.
struct LCAgentLiveWriteCard: View {
    let toolName: String
    let filePath: String
    let lineCount: Int
    let byteCount: Int
    let tailLines: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let preview = LCAgentDisplayHelpers.tailLines(of: tailLines, maxLines: 10)
        let greenForeground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                Image(systemName: "doc.text.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                Text("+^[\(lineCount) line](inflect: true)")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(greenForeground)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: lineCount)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background {
                        Capsule()
                            .fill(Color.green.opacity(colorScheme == .light ? 0.14 : 0.20))
                    }
            }

            HStack(spacing: 6) {
                if !toolName.isEmpty {
                    Text(toolName)
                        .font(.caption2.monospaced().weight(.medium))
                        .foregroundStyle(.secondary)
                }
                if filePath.contains("/") {
                    Text(filePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if byteCount > 0 {
                    Spacer(minLength: 4)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if !preview.isEmpty {
                ScrollView(.horizontal) {
                    Text(preview)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .scrollIndicators(.hidden)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(uiColor: .tertiarySystemGroupedBackground))
                }
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Writing \(filePath), \(lineCount) lines")
    }
}

// MARK: - Inline Unified Diff Card

/// Displays file diff statistics (`+N -M`), proportional change bar, and expandable hunk preview.
struct LCAgentDiffCard: View {
    let filePath: String
    let additions: Int
    let deletions: Int
    let unifiedDiff: String
    var onOpenInIDE: (() -> Void)? = nil

    @State private var isExpanded = false
    @State private var copyTick = 0
    @State private var copiedDiff = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.lcAgentOpenFileInBuilder) private var envOpenFileInBuilder

    private var additionForeground: Color {
        LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)
    }

    private var deletionForeground: Color {
        LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme)
    }

    private var diffStatsView: some View {
        HStack(spacing: 6) {
            Text("+\(additions)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(additionForeground)
            Text("-\(deletions)")
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(deletionForeground)
            LCAgentDiffChangeBar(additions: additions, deletions: deletions)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(.snappy(duration: 0.22)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Image(systemName: "doc.badge.gearshape")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)

                                Text(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)

                                Spacer(minLength: 6)

                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }

                            if filePath.contains("/") {
                                Text(filePath)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                            }

                            diffStatsView
                        }
                        .padding(.vertical, 4)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                Image(systemName: "doc.badge.gearshape")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 1) {
                                    Text(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if filePath.contains("/") {
                                        Text(filePath)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }

                                Spacer(minLength: 6)

                                diffStatsView
                                    .fixedSize()

                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }

                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.badge.gearshape")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tint)
                                        .accessibilityHidden(true)

                                    Text(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)

                                    Spacer(minLength: 6)

                                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                }

                                diffStatsView
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(filePath), \(additions) additions, \(deletions) deletions")
            .accessibilityHint(isExpanded ? "Collapses diff preview." : "Expands unified diff preview.")

            if isExpanded {
                let openBuilderAction: (() -> Void)? = onOpenInIDE ?? envOpenFileInBuilder.map { open in
                    { open(filePath) }
                }

                LCAgentRichDiffView(
                    unifiedDiff: unifiedDiff,
                    filePath: filePath,
                    isClosed: true,
                    showsHeader: false
                )

                HStack(spacing: 8) {
                    Spacer(minLength: 0)

                    Button {
                        UIPasteboard.general.string = unifiedDiff
                        copiedDiff = true
                        copyTick += 1
                    } label: {
                        Label(copiedDiff ? "Copied" : "Copy Diff", systemImage: copiedDiff ? "checkmark" : "doc.on.doc")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(copiedDiff ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 40)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .sensoryFeedback(.success, trigger: copyTick)
                    .accessibilityLabel(copiedDiff ? "Diff copied" : "Copy unified diff")

                    if let openBuilderAction {
                        Button {
                            openBuilderAction()
                        } label: {
                            Label("Open in Builder", systemImage: "hammer.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .frame(minHeight: 40)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copiedDiff = false
        }
    }
}

private struct LCAgentDiffChangeBar: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        LCAgentRichDiffChangeMeter(additions: additions, deletions: deletions)
    }
}

// MARK: - Expandable Tool Call Card

struct LCAgentToolCallCard: View {
    let toolName: String
    let summary: String
    let argumentsText: String
    let outputText: String?
    let isRunning: Bool
    let isError: Bool
    let durationSeconds: Double?
    var dumpId: String? = nil
    var onOpenDump: ((String) -> Void)? = nil

    @State private var isExpanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.lcAgentOpenFileInBuilder) private var openFileInBuilder

    private static let dumpInspectorToolNames: Set<String> = [
        "dump_create_from_app",
        "dump_summary",
        "dump_search",
        "dump_read_file"
    ]

    static func extractedDumpId(
        from toolCall: LCAgentToolCall,
        result: LCAgentToolResultPayload?
    ) -> String? {
        guard dumpInspectorToolNames.contains(toolCall.name),
              result?.isError == false else {
            return nil
        }

        if let args = toolCall.decodedArguments() {
            if let raw = args["dump_id"]?.stringValue ?? args["dumpId"]?.stringValue,
               let cleaned = sanitizeDumpIdCandidate(raw) {
                return cleaned
            }
        }

        if let content = result?.content,
           let parsed = extractDumpId(fromContent: content) {
            return parsed
        }

        return nil
    }

    static func extractedDumpId(
        toolName: String,
        argumentsText: String,
        outputText: String?,
        isError: Bool
    ) -> String? {
        guard dumpInspectorToolNames.contains(toolName),
              !isError,
              let outputText else {
            return nil
        }

        if !argumentsText.isEmpty,
           let data = argumentsText.data(using: .utf8),
           let value = try? JSONDecoder().decode(LCJSONValue.self, from: data),
           case .object(let args) = value {
            if let raw = args["dump_id"]?.stringValue ?? args["dumpId"]?.stringValue,
               let cleaned = sanitizeDumpIdCandidate(raw) {
                return cleaned
            }
        }

        return extractDumpId(fromContent: outputText)
    }

    private static func extractDumpId(fromContent content: String) -> String? {
        guard !content.isEmpty else { return nil }
        let lines = content.split(whereSeparator: \.isNewline)

        // Pass 1: explicit key-value lines (e.g. "- dump_id: <id>", "dumpId: <id>", "dump_id=<id>")
        for rawLine in lines.prefix(40) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            for marker in ["dump_id:", "dumpid:", "dump_id=", "dumpid="] {
                if let range = line.range(of: marker, options: .caseInsensitive) {
                    let tail = String(line[range.upperBound...])
                    if let candidate = firstTokenCandidate(in: tail) {
                        return candidate
                    }
                }
            }
        }

        // Pass 2: tool header conventions ("Created organized dump ...", "Manifest for <id>:", "Dump '<id>' ...")
        for rawLine in lines.prefix(12) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }

            if let range = line.range(of: "created organized dump", options: .caseInsensitive) {
                var tail = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                if tail.hasPrefix(":") {
                    tail = String(tail.dropFirst()).trimmingCharacters(in: .whitespaces)
                }
                if let candidate = firstTokenCandidate(in: tail) {
                    return candidate
                }
            }

            if line.hasPrefix("Manifest for ") {
                let tail = String(line.dropFirst("Manifest for ".count))
                if let candidate = firstTokenCandidate(in: tail) {
                    return candidate
                }
            }

            if line.hasPrefix("Dump '") {
                let afterQuote = line.dropFirst("Dump '".count)
                if let endQuote = afterQuote.firstIndex(of: "'") {
                    let raw = String(afterQuote[..<endQuote])
                    if let candidate = sanitizeDumpIdCandidate(raw) {
                        return candidate
                    }
                }
            }
        }

        return nil
    }

    private static func firstTokenCandidate(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let delimiters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;|()[]{}"))
        let token: String
        if let range = trimmed.rangeOfCharacter(from: delimiters) {
            token = String(trimmed[..<range.lowerBound])
        } else {
            token = trimmed
        }
        return sanitizeDumpIdCandidate(token)
    }

    private static func sanitizeDumpIdCandidate(_ raw: String) -> String? {
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'`():,.;"))
        let cleaned = raw.trimmingCharacters(in: trimChars)
        guard !cleaned.isEmpty,
              !cleaned.contains("/"),
              !cleaned.contains("\\"),
              cleaned.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return nil
        }
        let lower = cleaned.lowercased()
        guard lower != "nil",
              lower != "null",
              lower != "none",
              lower != "for",
              lower != "from",
              lower != "of",
              lower != "in" else {
            return nil
        }
        return cleaned
    }

    private var resolvedDumpId: String? {
        guard !isRunning, !isError else { return nil }
        if let explicit = LCAgentDisplayHelpers.nonEmpty(dumpId) {
            return explicit
        }
        return Self.extractedDumpId(
            toolName: toolName,
            argumentsText: argumentsText,
            outputText: outputText,
            isError: isError
        )
    }

    private var isFileEditTool: Bool {
        (toolName == "write_file" || toolName == "edit_file") && !isError
    }

    var body: some View {
        let actionDumpId = resolvedDumpId
        let showsOpenDumpAction = actionDumpId != nil && onOpenDump != nil
        let extractedArgPath = isFileEditTool
            ? LCAgentUnifiedDiffParser.extractFilePath(fromArgumentsJSON: argumentsText)
            : nil
        let extractedDiffInfo = (isFileEditTool && !isRunning)
            ? outputText.flatMap { LCAgentUnifiedDiffParser.extractEmbeddedDiff(from: $0) }
            : nil
        let parsedDiff = extractedDiffInfo.map {
            LCAgentUnifiedDiffParser.parse($0.diff, explicitFilePath: extractedArgPath)
        }
        let resolvedEditPath = extractedArgPath ?? parsedDiff?.resolvedFilePath

        VStack(alignment: .leading, spacing: 6) {
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(.snappy(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    statusGlyph

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(toolName)
                                .font(.caption.monospaced().weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if let durationSeconds, !isRunning {
                                Text(LCAgentDisplayHelpers.formatDuration(durationSeconds))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if !summary.isEmpty {
                            Text(summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 6)

                    if let parsedDiff, parsedDiff.additions > 0 || parsedDiff.deletions > 0 {
                        HStack(spacing: 4) {
                            Text("+\(parsedDiff.additions)")
                                .foregroundStyle(LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme))
                            Text("-\(parsedDiff.deletions)")
                                .foregroundStyle(LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme))
                        }
                        .font(.caption2.monospacedDigit().weight(.bold))
                        .fixedSize()
                    }

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tool \(toolName), \(isRunning ? "running" : (isError ? "failed" : "completed"))")
            .accessibilityHint(isExpanded ? "Collapses tool details." : "Expands tool arguments and result.")

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let extractedDiffInfo {
                        LCAgentRichDiffView(
                            unifiedDiff: extractedDiffInfo.diff,
                            filePath: resolvedEditPath,
                            isClosed: !isRunning,
                            showsHeader: true
                        )

                        if !extractedDiffInfo.summaryText.isEmpty {
                            Text(extractedDiffInfo.summaryText)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 2)
                        }
                    }

                    if !argumentsText.isEmpty {
                        LCAgentToolPayloadBlock(title: "Arguments", payload: argumentsText, tint: .secondary)
                    }

                    if extractedDiffInfo == nil, let outputText, !outputText.isEmpty {
                        LCAgentToolPayloadBlock(
                            title: isError ? "Error Output" : "Result",
                            payload: outputText,
                            tint: isError ? .red : .primary
                        )
                    }

                    if extractedDiffInfo == nil, let resolvedEditPath, let openFileInBuilder {
                        HStack {
                            Spacer(minLength: 0)
                            Button {
                                openFileInBuilder(resolvedEditPath)
                            } label: {
                                Label("Open in Builder", systemImage: "hammer.fill")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: 40)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.regular)
                        }
                    }
                }
                .padding(.bottom, showsOpenDumpAction ? 2 : 6)
            }

            if let actionDumpId, let onOpenDump {
                HStack {
                    Spacer(minLength: 0)
                    Button {
                        onOpenDump(actionDumpId)
                    } label: {
                        Label("Open in Dumps", systemImage: "archivebox.fill")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .fixedSize()
                    .accessibilityLabel("Open in Dumps")
                    .accessibilityHint("Opens organized binary dump \(actionDumpId) in the Dumps tab.")
                }
                .padding(.bottom, 6)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isError ? Color.red.opacity(0.08) : Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isError ? Color.red.opacity(0.28) : Color.primary.opacity(0.08), lineWidth: 0.75)
        }
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if isRunning {
            ProgressView()
                .controlSize(.mini)
        } else if isError {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.green)
                .accessibilityHidden(true)
        }
    }
}

private struct LCAgentToolPayloadBlock: View {
    let title: String
    let payload: String
    let tint: Color

    @State private var copyTick = 0
    @State private var copied = false
    @State private var showFullPayload = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = payload
                    copyTick += 1
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: copyTick)
                .accessibilityLabel("Copy \(title)")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(payload)
                    .font(.caption2.monospaced())
                    .foregroundStyle(tint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .lineLimit(12)
                if payload.count > 600 {
                    Button("View Full \(title)") { showFullPayload = true }
                        .font(.caption2.weight(.semibold))
                        .frame(minHeight: 44)
                }
            }
            .padding(8)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemGroupedBackground))
            }
        }
        .sheet(isPresented: $showFullPayload) {
            NavigationStack {
                ScrollView {
                    Text(payload)
                        .font(.caption2.monospaced())
                        .foregroundStyle(tint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showFullPayload = false }
                    }
                }
            }
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.5))
            copied = false
        }
    }
}
