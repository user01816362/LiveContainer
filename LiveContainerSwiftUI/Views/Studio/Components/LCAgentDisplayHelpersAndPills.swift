//
//  LCAgentDisplayHelpersAndPills.swift
//  LiveContainerSwiftUI
//
//  Formatting helpers, badge pills, model modality filters, picker rows, top-bar trigger, and MiniPlayer status accessory bar.
//

import SwiftUI

// MARK: - Formatting & Parsing Helpers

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

    nonisolated static func formatElapsed(from start: Date, to end: Date = Date()) -> String {
        let totalSeconds = max(0, Int(end.timeIntervalSince(start)))
        let minutes = totalSeconds / 60
        let seconds = totalSeconds % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

    nonisolated static func formatTokenCount(_ tokens: Int, includeUnit: Bool = true) -> String {
        let suffix = includeUnit ? " tok" : ""
        if tokens >= 1_000_000 {
            return String(format: "%.1fM%@", Double(tokens) / 1_000_000.0, suffix)
        }
        if tokens >= 1_000 {
            let value = Double(tokens) / 1_000.0
            if value >= 100 {
                return "\(tokens / 1_000)k\(suffix)"
            }
            return String(format: "%.1fk%@", value, suffix)
        }
        return "\(tokens)\(suffix)"
    }

    nonisolated static func formatContextWindow(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            let millions = Double(tokens) / 1_000_000.0
            if abs(millions - millions.rounded()) < 0.05 {
                return "\(Int(millions.rounded()))M"
            }
            return String(format: "%.1fM", millions)
        }
        if tokens >= 1_000 {
            return "\(tokens / 1_000)k"
        }
        return "\(tokens)"
    }

    nonisolated static func tailLines(of content: String, maxLines: Int = 10) -> String {
        guard !content.isEmpty, maxLines > 0 else { return "" }
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count <= maxLines {
            return content
        }
        return lines.suffix(maxLines).joined(separator: "\n")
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

    static func adaptiveBadgeForeground(for tint: Color, colorScheme: ColorScheme) -> Color {
        if tint == .secondary {
            return colorScheme == .light ? Color.primary.opacity(0.74) : .secondary
        }
        if tint == .primary {
            return .primary
        }
        return colorScheme == .light
            ? tint.mix(with: .black, by: 0.32)
            : tint.mix(with: .white, by: 0.12)
    }

    nonisolated static func fileDisplayName(for path: String) -> String {
        let components = path.split(separator: "/")
        return components.last.map(String.init) ?? path
    }
}

// MARK: - Badge Pill

struct LCAgentBadgePill: View {
    @Environment(\.colorScheme) private var colorScheme

    let label: String
    let systemImage: String?
    let tint: Color

    init(_ label: String, systemImage: String? = nil, tint: Color) {
        self.label = label
        self.systemImage = systemImage
        self.tint = tint
    }

    var body: some View {
        let foreground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: tint, colorScheme: colorScheme)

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
        .foregroundStyle(foreground)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background {
            Capsule()
                .fill(tint.opacity(colorScheme == .light ? 0.14 : 0.20))
        }
    }
}

// MARK: - Model Modality Filter & Capability Icons

enum LCAgentModelModalityFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case vision
    case audioVideo
    case thinking
    case imageGen
    case textOnly

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:
            return "All"
        case .vision:
            return "Vision"
        case .audioVideo:
            return "Audio/Video"
        case .thinking:
            return "Thinking"
        case .imageGen:
            return "Image Gen"
        case .textOnly:
            return "Text Only"
        }
    }

    var systemImage: String? {
        switch self {
        case .all:
            return nil
        case .vision:
            return "photo"
        case .audioVideo:
            return "waveform"
        case .thinking:
            return "brain"
        case .imageGen:
            return "photo.badge.plus"
        case .textOnly:
            return "textformat"
        }
    }

    var tint: Color {
        switch self {
        case .all:
            return .accentColor
        case .vision:
            return .blue
        case .audioVideo:
            return .teal
        case .thinking:
            return .purple
        case .imageGen:
            return .pink
        case .textOnly:
            return .secondary
        }
    }

    func matches(_ model: LCAgentModelOption) -> Bool {
        switch self {
        case .all:
            return true
        case .vision:
            return model.supportsVision
        case .audioVideo:
            return model.supportsAudio || model.supportsVideo
        case .thinking:
            return model.supportsThinking
        case .imageGen:
            return model.supportsImageGeneration
        case .textOnly:
            return model.isTextOnly
        }
    }
}

struct LCAgentModelModalityFilterBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var selectedFilter: LCAgentModelModalityFilter
    let models: [LCAgentModelOption]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(LCAgentModelModalityFilter.allCases) { filter in
                    let isSelected = filter == selectedFilter
                    let matchCount = models.reduce(into: 0) { count, model in
                        if filter.matches(model) { count += 1 }
                    }
                    let activeTint = filter == .textOnly ? Color.accentColor : filter.tint
                    let foreground: Color = isSelected
                        ? LCAgentDisplayHelpers.adaptiveBadgeForeground(for: activeTint, colorScheme: colorScheme)
                        : .primary

                    Button {
                        selectedFilter = filter
                    } label: {
                        HStack(spacing: 5) {
                            if let systemImage = filter.systemImage {
                                Image(systemName: systemImage)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(isSelected ? foreground : LCAgentDisplayHelpers.adaptiveBadgeForeground(for: filter.tint, colorScheme: colorScheme))
                                    .accessibilityHidden(true)
                            }
                            Text(filter.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(foreground)
                                .lineLimit(1)

                            if filter != .all && matchCount > 0 {
                                Text("\(matchCount)")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(minHeight: 34)
                        .background {
                            Capsule()
                                .fill(
                                    isSelected
                                        ? activeTint.opacity(colorScheme == .light ? 0.16 : 0.24)
                                        : Color(uiColor: .secondarySystemGroupedBackground)
                                )
                        }
                        .overlay {
                            Capsule()
                                .strokeBorder(
                                    isSelected ? activeTint.opacity(0.45) : Color.primary.opacity(0.08),
                                    lineWidth: 0.8
                                )
                        }
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(filter.title), \(matchCount) models")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .scrollIndicators(.hidden)
    }
}

struct LCAgentModelModalityIconsRow: View {
    @Environment(\.colorScheme) private var colorScheme

    let contextWindow: Int
    let supportsText: Bool
    let supportsVision: Bool
    let supportsAudio: Bool
    let supportsVideo: Bool
    let supportsDocuments: Bool
    let supportsThinking: Bool
    let supportsImageGeneration: Bool
    let supportsTools: Bool
    let isTextOnly: Bool

    init(model: LCAgentModelOption) {
        self.contextWindow = model.contextWindow
        self.supportsText = model.supportsText
        self.supportsVision = model.supportsVision
        self.supportsAudio = model.supportsAudio
        self.supportsVideo = model.supportsVideo
        self.supportsDocuments = model.supportsDocuments
        self.supportsThinking = model.supportsThinking
        self.supportsImageGeneration = model.supportsImageGeneration
        self.supportsTools = model.supportsTools
        self.isTextOnly = model.isTextOnly
    }

    init(
        contextWindow: Int,
        supportsText: Bool = true,
        supportsVision: Bool = false,
        supportsAudio: Bool = false,
        supportsVideo: Bool = false,
        supportsDocuments: Bool = false,
        supportsThinking: Bool = false,
        supportsImageGeneration: Bool = false,
        supportsTools: Bool = true,
        isTextOnly: Bool? = nil
    ) {
        self.contextWindow = contextWindow
        self.supportsText = supportsText
        self.supportsVision = supportsVision
        self.supportsAudio = supportsAudio
        self.supportsVideo = supportsVideo
        self.supportsDocuments = supportsDocuments
        self.supportsThinking = supportsThinking
        self.supportsImageGeneration = supportsImageGeneration
        self.supportsTools = supportsTools
        self.isTextOnly = isTextOnly ?? (
            !supportsVision
            && !supportsAudio
            && !supportsVideo
            && !supportsImageGeneration
        )
    }

    @ViewBuilder
    private var contextBadge: some View {
        if contextWindow > 0 {
            let formatted = LCAgentDisplayHelpers.formatContextWindow(contextWindow)
            LCAgentBadgePill("\(formatted) ctx", tint: .secondary)
                .accessibilityLabel("\(formatted) token context window")
        }
    }

    @ViewBuilder
    private var modalityBadges: some View {
        if supportsText {
            if isTextOnly {
                textOnlyPill
            } else {
                textIconBadge
            }
        }
        if supportsVision {
            iconBadge(systemImage: "photo", tint: .blue, accessibilityLabel: "Supports vision and image input")
        }
        if supportsAudio {
            iconBadge(systemImage: "waveform", tint: .teal, accessibilityLabel: "Supports audio input")
        }
        if supportsVideo {
            iconBadge(systemImage: "film", tint: .indigo, accessibilityLabel: "Supports video input")
        }
        if supportsDocuments {
            iconBadge(systemImage: "doc.text", tint: .orange, accessibilityLabel: "Supports documents and PDF input")
        }
        if supportsThinking {
            iconBadge(systemImage: "brain", tint: .purple, accessibilityLabel: "Supports thinking and reasoning")
        }
        if supportsImageGeneration {
            iconBadge(systemImage: "photo.badge.plus", tint: .pink, accessibilityLabel: "Supports image generation")
        }
    }

    @ViewBuilder
    private var noToolsBadge: some View {
        if !supportsTools {
            LCAgentBadgePill("No Tools", systemImage: "slash.circle", tint: .orange)
                .accessibilityLabel("Does not support tool calling")
        }
    }

    private var textIconBadge: some View {
        let foreground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .secondary, colorScheme: colorScheme)
        return Text("T")
            .font(.caption2.monospaced().weight(.bold))
            .foregroundStyle(foreground)
            .frame(minWidth: 20, minHeight: 20)
            .padding(.horizontal, 3)
            .background {
                Capsule()
                    .fill(Color.secondary.opacity(colorScheme == .light ? 0.14 : 0.22))
            }
            .overlay {
                Capsule()
                    .strokeBorder(Color.secondary.opacity(colorScheme == .light ? 0.16 : 0.24), lineWidth: 0.5)
            }
            .accessibilityLabel("Supports text input")
    }

    private var textOnlyPill: some View {
        let foreground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .secondary, colorScheme: colorScheme)
        return HStack(spacing: 3) {
            Text("T")
                .font(.caption2.monospaced().weight(.bold))
            Text("· Text")
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(foreground)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .frame(minHeight: 20)
        .background {
            Capsule()
                .fill(Color.secondary.opacity(colorScheme == .light ? 0.14 : 0.22))
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.secondary.opacity(colorScheme == .light ? 0.16 : 0.24), lineWidth: 0.5)
        }
        .accessibilityLabel("Text only model")
    }

    private func iconBadge(systemImage: String, tint: Color, accessibilityLabel: String) -> some View {
        let foreground = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: tint, colorScheme: colorScheme)
        return Image(systemName: systemImage)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(foreground)
            .frame(minWidth: 20, minHeight: 20)
            .padding(.horizontal, 4)
            .background {
                Capsule()
                    .fill(tint.opacity(colorScheme == .light ? 0.14 : 0.22))
            }
            .overlay {
                Capsule()
                    .strokeBorder(tint.opacity(colorScheme == .light ? 0.18 : 0.28), lineWidth: 0.5)
            }
            .accessibilityLabel(accessibilityLabel)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) {
                contextBadge
                modalityBadges
                noToolsBadge
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    modalityBadges
                }
                HStack(spacing: 5) {
                    contextBadge
                    noToolsBadge
                }
            }
        }
    }
}

// MARK: - Shared Model Picker Row

struct LCAgentModelPickerRow: View {
    let displayName: String
    let modelID: String
    let contextWindow: Int
    let supportsText: Bool
    let supportsVision: Bool
    let supportsAudio: Bool
    let supportsVideo: Bool
    let supportsDocuments: Bool
    let supportsThinking: Bool
    let supportsImageGeneration: Bool
    let supportsTools: Bool
    let isTextOnly: Bool
    let isSelected: Bool
    let onSelect: () -> Void

    init(
        displayName: String,
        modelID: String,
        contextWindow: Int,
        supportsThinking: Bool,
        supportsVision: Bool,
        isSelected: Bool,
        onSelect: @escaping () -> Void
    ) {
        self.displayName = displayName
        self.modelID = modelID
        self.contextWindow = contextWindow
        self.supportsText = true
        self.supportsVision = supportsVision
        self.supportsAudio = false
        self.supportsVideo = false
        self.supportsDocuments = false
        self.supportsThinking = supportsThinking
        self.supportsImageGeneration = false
        self.supportsTools = true
        self.isTextOnly = !supportsVision
        self.isSelected = isSelected
        self.onSelect = onSelect
    }

    init(
        model: LCAgentModelOption,
        isSelected: Bool,
        onSelect: @escaping () -> Void
    ) {
        self.displayName = model.displayName
        self.modelID = model.id
        self.contextWindow = model.contextWindow
        self.supportsText = model.supportsText
        self.supportsVision = model.supportsVision
        self.supportsAudio = model.supportsAudio
        self.supportsVideo = model.supportsVideo
        self.supportsDocuments = model.supportsDocuments
        self.supportsThinking = model.supportsThinking
        self.supportsImageGeneration = model.supportsImageGeneration
        self.supportsTools = model.supportsTools
        self.isTextOnly = model.isTextOnly
        self.isSelected = isSelected
        self.onSelect = onSelect
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text(modelID)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    LCAgentModelModalityIconsRow(
                        contextWindow: contextWindow,
                        supportsText: supportsText,
                        supportsVision: supportsVision,
                        supportsAudio: supportsAudio,
                        supportsVideo: supportsVideo,
                        supportsDocuments: supportsDocuments,
                        supportsThinking: supportsThinking,
                        supportsImageGeneration: supportsImageGeneration,
                        supportsTools: supportsTools,
                        isTextOnly: isTextOnly
                    )
                }

                Spacer(minLength: 8)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Selected model")
                }
            }
            .padding(.vertical, 3)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
        LCTopBarStatusButton(
            systemImage: status.hasPendingQuestions ? "questionmark.bubble.fill" : "sparkles",
            isBusy: status.isRunning && !status.hasPendingQuestions,
            badgeColor: status.hasPendingQuestions ? .orange : nil,
            accessibilityLabelText: accessibilityTitle(for: status),
            accessibilityHintText: "Opens LiveContainer Studio with AI Agent, IDE, and Binary Dumps.",
            largeContentTitle: "Studio",
            action: action
        )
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
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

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
            if placement == .inline {
                HStack(spacing: 8) {
                    accessoryIcon
                        .frame(width: 20, height: 20)

                    Text(headline)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if status.hasPendingQuestions {
                        Image(systemName: "bubble.left.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 36)
                .contentShape(Capsule())
            } else {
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
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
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
