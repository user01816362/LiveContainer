//
//  LCAgentComponents.swift
//  LiveContainerSwiftUI
//
//  Liquid Glass reusable components & modal sheets for the LiveContainer Studio
//  AI Agent: top-bar Studio trigger, TabView MiniPlayer status accessory, live
//  streaming write preview, unified diff cards, expandable tool call cards,
//  collapsible thinking blocks, interactive ask_user cards, queued steer chips,
//  and Session History / APFS Checkpoint / Fresh-Eyes Review sheets.
//

import SwiftUI
import UIKit

// MARK: - Formatting & Parsing Helpers

struct LCAgentDiffLine: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case header
        case hunk
        case addition
        case deletion
        case context
    }

    let id: Int
    let kind: Kind
    let text: String
}

enum LCAgentDisplayHelpers {
    nonisolated static func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        return nonEmpty(value)
    }

    nonisolated static func unwrapThread(_ thread: LCAgentSessionThread) -> LCAgentSessionThread? {
        thread
    }

    nonisolated static func unwrapThread(_ thread: LCAgentSessionThread?) -> LCAgentSessionThread? {
        thread
    }

    nonisolated static func formatTimestamp(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }

    nonisolated static func formatTimeOnly(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    nonisolated static func formatDuration(_ seconds: Double) -> String {
        if seconds < 1.0 {
            return "\(Int((seconds * 1000).rounded()))ms"
        }
        return String(format: "%.1fs", seconds)
    }

    nonisolated static func tailLines(of content: String, maxLines: Int = 10) -> String {
        guard !content.isEmpty, maxLines > 0 else { return "" }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count <= maxLines {
            return content
        }
        return lines.suffix(maxLines).joined(separator: "\n")
    }

    nonisolated static func parseDiffLines(_ diff: String) -> [LCAgentDiffLine] {
        let rawLines = diff.split(separator: "\n", omittingEmptySubsequences: false)
        var parsed: [LCAgentDiffLine] = []
        parsed.reserveCapacity(rawLines.count)

        for (index, raw) in rawLines.enumerated() {
            let line = String(raw)
            let kind: LCAgentDiffLine.Kind
            if line.hasPrefix("@@") {
                kind = .hunk
            } else if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
                kind = .header
            } else if line.hasPrefix("+") {
                kind = .addition
            } else if line.hasPrefix("-") {
                kind = .deletion
            } else {
                kind = .context
            }
            parsed.append(LCAgentDiffLine(id: index, kind: kind, text: line))
        }
        return parsed
    }

    static func severityTint(for rawSeverity: String) -> Color {
        switch rawSeverity.lowercased() {
        case "critical", "error", "high":
            return .red
        case "warning", "medium":
            return .orange
        case "low", "suggestion", "info":
            return .blue
        default:
            return .secondary
        }
    }

    nonisolated static func severityIcon(for rawSeverity: String) -> String {
        switch rawSeverity.lowercased() {
        case "critical", "error", "high":
            return "exclamationmark.octagon.fill"
        case "warning", "medium":
            return "exclamationmark.triangle.fill"
        case "low", "suggestion", "info":
            return "info.circle.fill"
        default:
            return "sparkle"
        }
    }

    nonisolated static func fileDisplayName(for path: String) -> String {
        let components = path.split(separator: "/")
        return components.last.map(String.init) ?? path
    }
}

// MARK: - Badge Pill

struct LCAgentBadgePill: View {
    let label: String
    let systemImage: String?
    let tint: Color

    init(_ label: String, systemImage: String? = nil, tint: Color) {
        self.label = label
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(label)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            Capsule()
                .fill(tint.opacity(0.14))
        }
    }
}

// MARK: - Top-Bar Studio Trigger Button

/// Compact top-bar Studio / AI Agent trigger button placed in `.topBarLeading`.
/// Reads `LCAgentSessionManager.shared.statusSummary` directly so the enclosing
/// app list does not invalidate when agent streaming status changes.
struct LCAgentTopBarButton: View {
    let action: () -> Void
    private let manager = LCAgentSessionManager.shared

    var body: some View {
        let status = manager.statusSummary
        Button(action: action) {
            Group {
                if status.hasPendingQuestions {
                    Image(systemName: "questionmark.bubble.fill")
                        .foregroundStyle(.orange)
                        .symbolEffect(.pulse, isActive: true)
                } else if status.isRunning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "sparkles")
                }
            }
        }
        .accessibilityLabel(accessibilityTitle(for: status))
        .accessibilityHint("Opens LiveContainer Studio with AI Agent, IDE, and Binary Dumps.")
    }

    private func accessibilityTitle(for status: LCAgentStatusSummary) -> String {
        if status.hasPendingQuestions {
            return "Studio AI Agent — Question Pending"
        } else if status.isRunning {
            return "Studio AI Agent — Running"
        }
        return "Open LiveContainer Studio"
    }
}

// MARK: - TabView Bottom Accessory MiniPlayer

/// Sleek Liquid Glass MiniPlayer status bar hosted inside `TabView.tabViewBottomAccessory`.
struct LCAgentStatusAccessoryBar: View {
    let status: LCAgentStatusSummary
    let onTap: () -> Void

    var body: some View {
        let headline = status.hasPendingQuestions
            ? "Agent Needs Input"
            : (LCAgentDisplayHelpers.nonEmpty(status.phaseText) ?? LCAgentDisplayHelpers.nonEmpty(status.sessionTitle) ?? "Studio Agent")
        let subtitle = LCAgentDisplayHelpers.nonEmpty(status.detailText)
            ?? LCAgentDisplayHelpers.nonEmpty(status.sessionTitle)
            ?? (status.hasPendingQuestions ? "Tap to answer pending question" : "Working in background…")

        Button(action: onTap) {
            HStack(spacing: 10) {
                accessoryIcon
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 1) {
                    Text(headline)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                if status.hasPendingQuestions {
                    LCAgentBadgePill("Reply", systemImage: "bubble.left.fill", tint: .orange)
                } else {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(headline). \(subtitle)")
        .accessibilityHint("Opens the Studio AI Agent sheet.")
    }

    @ViewBuilder
    private var accessoryIcon: some View {
        if status.hasPendingQuestions {
            Image(systemName: "questionmark.bubble.fill")
                .font(.body.weight(.semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
        } else if status.isRunning {
            ProgressView()
                .controlSize(.small)
        } else {
            Image(systemName: "sparkles")
                .font(.body.weight(.semibold))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Live Write Preview Card

/// Displays an in-progress streaming file write with animated numeric line count.
struct LCAgentLiveWriteCard: View {
    let toolName: String
    let filePath: String
    let lineCount: Int
    let byteCount: Int
    let tailLines: String

    var body: some View {
        let preview = LCAgentDisplayHelpers.tailLines(of: tailLines, maxLines: 10)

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
                Text("+\(lineCount) lines")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.green)
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.2), value: lineCount)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background {
                        Capsule()
                            .fill(Color.green.opacity(0.14))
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
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(preview)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.secondary.opacity(0.10))
                }
            }
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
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

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.22)) {
                    isExpanded.toggle()
                }
            } label: {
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

                    HStack(spacing: 6) {
                        Text("+\(additions)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.green)
                        Text("-\(deletions)")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.red)
                        LCAgentDiffChangeBar(additions: additions, deletions: deletions)
                    }

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(filePath), \(additions) additions, \(deletions) deletions")
            .accessibilityHint(isExpanded ? "Collapses diff preview." : "Expands unified diff preview.")

            if isExpanded {
                LCAgentDiffHunkBody(unifiedDiff: unifiedDiff)

                if let onOpenInIDE {
                    HStack {
                        Spacer()
                        Button {
                            onOpenInIDE()
                        } label: {
                            Label("Open in IDE", systemImage: "chevron.left.forwardslash.chevron.right")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.glass)
                        .controlSize(.mini)
                    }
                }
            }
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }
}

private struct LCAgentDiffChangeBar: View {
    let additions: Int
    let deletions: Int

    var body: some View {
        let total = max(additions + deletions, 1)
        let segments = 5
        let greenCount = additions == 0 ? 0 : max(1, Int((Double(additions) / Double(total) * Double(segments)).rounded()))
        let redCount = deletions == 0 ? 0 : min(segments - greenCount, max(1, segments - greenCount))
        let neutralCount = max(0, segments - greenCount - redCount)

        HStack(spacing: 2) {
            ForEach(0..<greenCount, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.green)
                    .frame(width: 5, height: 6)
            }
            ForEach(0..<redCount, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.red)
                    .frame(width: 5, height: 6)
            }
            ForEach(0..<neutralCount, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.28))
                    .frame(width: 5, height: 6)
            }
        }
        .accessibilityHidden(true)
    }
}

private struct LCAgentDiffHunkBody: View {
    let unifiedDiff: String

    var body: some View {
        let lines = LCAgentDisplayHelpers.parseDiffLines(unifiedDiff)
        ScrollView(.horizontal, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(lines) { line in
                    Text(line.text.isEmpty ? " " : line.text)
                        .font(.caption2.monospaced())
                        .foregroundStyle(foregroundColor(for: line.kind))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 1.5)
                        .background {
                            backgroundColor(for: line.kind)
                        }
                }
            }
            .padding(.vertical, 4)
        }
        .frame(maxHeight: 240)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        }
        .textSelection(.enabled)
    }

    private func foregroundColor(for kind: LCAgentDiffLine.Kind) -> Color {
        switch kind {
        case .addition: return .green
        case .deletion: return .red
        case .hunk: return .accentColor
        case .header: return .secondary
        case .context: return .primary
        }
    }

    private func backgroundColor(for kind: LCAgentDiffLine.Kind) -> Color {
        switch kind {
        case .addition: return Color.green.opacity(0.14)
        case .deletion: return Color.red.opacity(0.14)
        case .hunk: return Color.accentColor.opacity(0.10)
        case .header, .context: return .clear
        }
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

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    isExpanded.toggle()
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

                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Tool \(toolName), \(isRunning ? "running" : (isError ? "failed" : "completed"))")
            .accessibilityHint(isExpanded ? "Collapses tool details." : "Expands tool arguments and result.")

            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !argumentsText.isEmpty {
                        LCAgentToolPayloadBlock(title: "Arguments", payload: argumentsText, tint: .secondary)
                    }
                    if let outputText, !outputText.isEmpty {
                        LCAgentToolPayloadBlock(
                            title: isError ? "Error Output" : "Result",
                            payload: outputText,
                            tint: isError ? .red : .primary
                        )
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isError ? Color.red.opacity(0.08) : Color.secondary.opacity(0.09))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(isError ? Color.red.opacity(0.28) : Color.secondary.opacity(0.18), lineWidth: 0.75)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    UIPasteboard.general.string = payload
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Copy \(title)")
            }

            ScrollView(.vertical) {
                Text(payload)
                    .font(.caption2.monospaced())
                    .foregroundStyle(tint)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 160)
            .padding(8)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.secondary.opacity(0.08))
            }
        }
    }
}

// MARK: - Collapsible Thinking Card

struct LCAgentThinkingCard: View {
    let thinkingText: String
    let isStreaming: Bool

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    if isStreaming {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "brain.head.profile")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Text(isStreaming ? "Thinking…" : "Thought Process")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isStreaming ? "Agent is thinking" : "Agent thought process")
            .accessibilityHint(isExpanded ? "Collapses reasoning text." : "Expands reasoning text.")

            if isExpanded {
                ScrollView(.vertical) {
                    Text(thinkingText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 180)
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        }
    }
}

// MARK: - Interactive Ask-User Question Card

struct LCAgentQuestionCard: View {
    let questions: [LCAgentQuestion]
    let onSubmit: ([String: String]) -> Void

    @State private var selectedOptions: [String: String] = [:]
    @State private var customAnswers: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(questions.count == 1 ? "Agent Question" : "Agent Questions (\(questions.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                LCAgentBadgePill("Input Needed", tint: .orange)
            }

            ForEach(questions) { question in
                LCAgentSingleQuestionBlock(
                    question: question,
                    selectedOption: selectedOptions[question.id],
                    onSelectOption: { option in
                        selectedOptions[question.id] = option
                        customAnswers[question.id] = ""
                    },
                    onCustomTextChanged: { newValue in
                        customAnswers[question.id] = newValue
                    }
                )
            }

            HStack {
                Spacer()
                Button {
                    submitCollectedAnswers()
                } label: {
                    Label("Submit Answer", systemImage: "paperplane.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.glassProminent)
                .disabled(!allQuestionsAnswered)
            }
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        }
    }

    private var allQuestionsAnswered: Bool {
        guard !questions.isEmpty else { return false }
        return questions.allSatisfy { resolvedAnswer(for: $0) != nil }
    }

    private func resolvedAnswer(for question: LCAgentQuestion) -> String? {
        let custom = customAnswers[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if question.allowFreeText && !custom.isEmpty {
            return custom
        }
        if let chosen = selectedOptions[question.id], !chosen.isEmpty {
            return chosen
        }
        if !custom.isEmpty {
            return custom
        }
        return nil
    }

    private func submitCollectedAnswers() {
        var result: [String: String] = [:]
        for question in questions {
            if let answer = resolvedAnswer(for: question) {
                result[question.id] = answer
            }
        }
        guard !result.isEmpty else { return }
        onSubmit(result)
    }
}

private struct LCAgentSingleQuestionBlock: View {
    let question: LCAgentQuestion
    let selectedOption: String?
    let onSelectOption: (String) -> Void
    let onCustomTextChanged: (String) -> Void

    @State private var customText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.prompt)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)

            if !question.options.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(question.options, id: \.self) { option in
                        let isSelected = selectedOption == option && customText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                        Button {
                            customText = ""
                            onSelectOption(option)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                    .font(.subheadline)
                                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                Text(option)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08))
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if question.allowFreeText || question.options.isEmpty {
                TextField(question.options.isEmpty ? "Type your answer…" : "Or enter a custom answer…", text: $customText)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.secondary.opacity(0.10))
                    }
                    .onChange(of: customText) { _, newValue in
                        onCustomTextChanged(newValue)
                    }
            }
        }
    }
}

// MARK: - Queued Steering Chip

struct LCAgentQueuedSteerChip: View {
    let text: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.turn.down.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove queued steer: \(text)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular, in: .capsule)
    }
}

// MARK: - Interrupted / Failed Turn Recovery Banner

struct LCAgentInterruptedBanner: View {
    let title: String
    let detail: String
    let showResume: Bool
    let onResume: () -> Void
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                }
                Spacer(minLength: 4)
            }

            HStack(spacing: 10) {
                if showResume {
                    Button {
                        onResume()
                    } label: {
                        Label("Resume", systemImage: "play.fill")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                }

                Button {
                    onRetry()
                } label: {
                    Label("Retry Last Turn", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.30), lineWidth: 0.75)
        }
    }
}

// MARK: - Session History Sheet

struct LCAgentSessionHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    var body: some View {
        NavigationStack {
            List {
                if manager.sessions.isEmpty {
                    ContentUnavailableView(
                        "No Conversations Yet",
                        systemImage: "bubble.left.and.bubble.right",
                        description: Text("Start a new AI Agent session to inspect apps, dumps, or Studio projects.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    let currentThreadId = LCAgentDisplayHelpers.unwrapThread(manager.currentThread)?.id
                    ForEach(manager.sessions) { session in
                        let isActive = session.id == currentThreadId
                        LCAgentSessionRow(
                            title: session.title,
                            updatedAt: session.updatedAt,
                            messageCount: session.messageCount,
                            isActive: isActive,
                            onSelect: {
                                manager.switchSession(id: session.id)
                                dismiss()
                            }
                        )
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                manager.deleteSession(id: session.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Agent Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        manager.createNewSession(projectId: manager.activeProjectId)
                        dismiss()
                    } label: {
                        Label("New Session", systemImage: "square.and.pencil")
                    }
                }
            }
        }
    }
}

private struct LCAgentSessionRow: View {
    let title: String
    let updatedAt: Date
    let messageCount: Int
    let isActive: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title.isEmpty ? "Untitled Session" : title)
                        .font(.body.weight(isActive ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(2)

                    HStack(spacing: 8) {
                        Text(LCAgentDisplayHelpers.formatTimestamp(updatedAt))
                        Text("·")
                        Text("\(messageCount) messages")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                if isActive {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Current session")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - APFS Checkpoint Sheet

struct LCAgentCheckpointSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    @State private var checkpoints: [LCAgentCheckpoint] = []
    @State private var newLabel = ""
    @State private var pendingRestore: LCAgentCheckpoint?
    @State private var errorMessage: String?
    @State private var statusBanner: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        TextField("Checkpoint label (optional)", text: $newLabel)
                            .textFieldStyle(.plain)
                        Button {
                            createCheckpoint()
                        } label: {
                            Text("Snapshot")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                    }
                } header: {
                    Text("Create Workspace Snapshot")
                } footer: {
                    Text("Creates a fast APFS copy-on-write snapshot of the active Studio project so you can safely roll back agent edits.")
                }

                if let statusBanner {
                    Section {
                        Label(statusBanner, systemImage: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.green)
                    }
                }

                Section {
                    if checkpoints.isEmpty {
                        ContentUnavailableView(
                            "No Checkpoints",
                            systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90",
                            description: Text("Manual snapshots and automatic pre-edit checkpoints appear here.")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(checkpoints) { checkpoint in
                            LCAgentCheckpointRow(
                                label: checkpoint.label,
                                createdAt: checkpoint.createdAt,
                                fileCount: checkpoint.fileCount,
                                onRestore: {
                                    pendingRestore = checkpoint
                                }
                            )
                        }
                    }
                } header: {
                    Text("Saved Checkpoints (\(checkpoints.count))")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Checkpoints")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        reloadCheckpoints()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Reload Checkpoints")
                }
            }
            .confirmationDialog(
                "Restore Checkpoint?",
                item: $pendingRestore,
                titleVisibility: .visible
            ) { checkpoint in
                Button("Restore \"\(checkpoint.label)\"", role: .destructive) {
                    restore(checkpoint)
                }
                Button("Cancel", role: .cancel) {}
            } message: { checkpoint in
                Text("This replaces the current workspace files with the snapshot from \(LCAgentDisplayHelpers.formatTimestamp(checkpoint.createdAt)).")
            }
            .alert("Checkpoint Error", item: $errorMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .onAppear {
                reloadCheckpoints()
            }
        }
    }

    private func reloadCheckpoints() {
        checkpoints = manager.listCheckpoints()
    }

    private func createCheckpoint() {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = trimmed.isEmpty ? "Manual Snapshot" : trimmed
        do {
            _ = try manager.createManualCheckpoint(label: label)
            newLabel = ""
            statusBanner = "Saved checkpoint \"\(label)\"."
            reloadCheckpoints()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func restore(_ checkpoint: LCAgentCheckpoint) {
        do {
            try manager.restoreCheckpoint(checkpoint)
            statusBanner = "Restored \"\(checkpoint.label)\"."
            reloadCheckpoints()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct LCAgentCheckpointRow: View {
    let label: String
    let createdAt: Date
    let fileCount: Int
    let onRestore: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                HStack(spacing: 6) {
                    Text(LCAgentDisplayHelpers.formatTimestamp(createdAt))
                    if fileCount > 0 {
                        Text("·")
                        Text("\(fileCount) files")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button("Restore", action: onRestore)
                .buttonStyle(.glass)
                .controlSize(.small)
        }
    }
}

// MARK: - Fresh-Eyes Code Review Sheet

struct LCAgentReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    var body: some View {
        let selectedCount = manager.reviewFindings.filter(\.isSelected).count

        NavigationStack {
            VStack(spacing: 0) {
                List {
                    if manager.isReviewing {
                        Section {
                            HStack(spacing: 12) {
                                ProgressView()
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Running Fresh-Eyes Review…")
                                        .font(.subheadline.weight(.semibold))
                                    Text("Auditing recent diffs, Swift 6 concurrency, and edge cases.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }

                    if manager.reviewFindings.isEmpty && !manager.isReviewing {
                        Section {
                            ContentUnavailableView(
                                "No Review Findings",
                                systemImage: "checkmark.seal",
                                description: Text("Run a Fresh-Eyes Review to scan the active project and recent edits for bugs or regressions.")
                            )
                            .listRowBackground(Color.clear)
                        }
                    } else if !manager.reviewFindings.isEmpty {
                        Section {
                            ForEach(manager.reviewFindings) { finding in
                                LCAgentReviewFindingRow(
                                    title: finding.title,
                                    detail: finding.detail,
                                    severity: finding.severity,
                                    filePath: finding.file,
                                    lineNumber: finding.line,
                                    isSelected: finding.isSelected,
                                    onToggle: {
                                        toggleSelection(for: finding.id)
                                    }
                                )
                            }
                        } header: {
                            Text("Findings (\(manager.reviewFindings.count))")
                        }
                    }
                }
                .listStyle(.insetGrouped)

                if !manager.reviewFindings.isEmpty {
                    HStack(spacing: 12) {
                        Text("\(selectedCount) selected")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button {
                            manager.fixSelectedReviewFindings()
                            dismiss()
                        } label: {
                            Label("Fix Selected", systemImage: "wand.and.stars")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(selectedCount == 0 || manager.isRunning)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular, in: .rect(cornerRadius: 0))
                }
            }
            .navigationTitle("Fresh-Eyes Review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await manager.runFreshEyesReview() }
                    } label: {
                        Label("Run Review", systemImage: "sparkles.rectangle.stack")
                    }
                    .disabled(manager.isReviewing || manager.isRunning)
                }
            }
        }
    }

    private func toggleSelection(for id: UUID) {
        if let index = manager.reviewFindings.firstIndex(where: { $0.id == id }) {
            manager.reviewFindings[index].isSelected.toggle()
        }
    }
}

private struct LCAgentReviewFindingRow: View {
    let title: String
    let detail: String
    let severity: String
    let filePath: String?
    let lineNumber: Int?
    let isSelected: Bool
    let onToggle: () -> Void

    var body: some View {
        let tint = LCAgentDisplayHelpers.severityTint(for: severity)

        Button(action: onToggle) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        LCAgentBadgePill(
                            severity.capitalized,
                            systemImage: LCAgentDisplayHelpers.severityIcon(for: severity),
                            tint: tint
                        )
                        if let filePath, !filePath.isEmpty {
                            Text(locationLabel(filePath: filePath, line: lineNumber))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }

                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)

                    if !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(severity) finding: \(title)")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityHint("Toggles whether this finding is included in Fix Selected.")
    }

    private func locationLabel(filePath: String, line: Int?) -> String {
        let name = LCAgentDisplayHelpers.fileDisplayName(for: filePath)
        if let line, line > 0 {
            return "\(name):\(line)"
        }
        return name
    }
}
