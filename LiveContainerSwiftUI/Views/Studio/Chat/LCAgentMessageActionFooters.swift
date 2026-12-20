//
//  LCAgentMessageActionFooters.swift
//  LiveContainerSwiftUI
//
//  Assistant and user message action footers plus the context usage popover.
//

import SwiftUI
import UIKit

// MARK: - Context Usage Popover

struct LCAgentContextUsagePopover: View {
    let modelDisplayName: String
    let activeContextTokens: Int
    let isActiveContextEstimated: Bool
    let lastTurnCacheReadTokens: Int
    let lastTurnCacheHitPercent: Int
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let cacheWriteTokens: Int
    let reasoningTokens: Int
    let estimatedCostUSD: Double
    let contextWindow: Int
    let usageRatio: Double
    let usageTint: Color
    let onStartFreshSession: () -> Void

    private var sessionTotalTokens: Int {
        inputTokens + outputTokens
    }

    private var percentText: String {
        "\(Int((usageRatio * 100).rounded()))%"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Context Window")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                LCAgentBadgePill(percentText, tint: usageTint)
            }

            ProgressView(value: usageRatio)
                .tint(usageTint)

            VStack(alignment: .leading, spacing: 6) {
                popoverRow(label: "Model", value: modelDisplayName)
                popoverRow(label: "Context Limit", value: "\(LCAgentDisplayHelpers.formatContextWindow(contextWindow)) tokens")
                popoverRow(
                    label: isActiveContextEstimated ? "Active Context (Est.)" : "Active Context",
                    value: isActiveContextEstimated ? "~\(activeContextTokens.formatted())" : activeContextTokens.formatted()
                )
                if lastTurnCacheReadTokens > 0 {
                    popoverRow(
                        label: "Last Turn Cache Hit",
                        value: "\(lastTurnCacheReadTokens.formatted()) (\(lastTurnCacheHitPercent)%)",
                        valueTint: .green
                    )
                }

                Divider()
                    .padding(.vertical, 2)

                popoverRow(label: "Session Input", value: inputTokens.formatted())
                popoverRow(label: "Session Output", value: outputTokens.formatted())
                if cacheReadTokens > 0 {
                    popoverRow(label: "Saved Cache Reads", value: cacheReadTokens.formatted(), valueTint: .green)
                }
                if cacheWriteTokens > 0 {
                    popoverRow(label: "Cache Writes", value: cacheWriteTokens.formatted())
                }
                if reasoningTokens > 0 {
                    popoverRow(label: "Reasoning Tokens", value: reasoningTokens.formatted())
                }
                popoverRow(label: "Session Total", value: sessionTotalTokens.formatted())
                if estimatedCostUSD > 0 {
                    popoverRow(label: "Est. Cost", value: String(format: "$%.4f", estimatedCostUSD))
                }
            }

            if usageRatio >= 0.75 {
                Label(
                    usageRatio >= 0.90
                        ? "Context is nearly full. Start a fresh session to avoid truncation."
                        : "Context usage is getting high. Consider starting a fresh session soon.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(usageTint)
            }

            if usageRatio >= 0.75 {
                Button(action: onStartFreshSession) {
                    Label("Start Fresh Session", systemImage: "square.and.pencil")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .buttonSizing(.flexible)
                .tint(usageTint)
            } else {
                Button(action: onStartFreshSession) {
                    Label("Start Fresh Session", systemImage: "square.and.pencil")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .buttonSizing(.flexible)
            }
        }
        .padding(16)
        .frame(minWidth: 240, idealWidth: 270, maxWidth: 340)
    }

    private func popoverRow(label: String, value: String, valueTint: Color = .primary) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(valueTint)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

// MARK: - User Action Footer

struct LCAgentUserActionFooter: View {
    let createdAt: Date
    let wasEdited: Bool
    let displayText: String
    let isRunning: Bool
    let onEdit: () -> Void
    let onFork: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 4) {
                Text(LCAgentDisplayHelpers.formatTimeOnly(createdAt))
                if wasEdited {
                    Text("· Edited")
                }
            }
            .font(.caption2)
            .foregroundStyle(Color.secondary)

            if !displayText.isEmpty || !isRunning {
                Menu {
                    if !displayText.isEmpty {
                        Button("Copy", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = displayText
                        }
                        if !isRunning {
                            Button("Edit & Resend", systemImage: "pencil", action: onEdit)
                        }
                    }
                    if !isRunning {
                        Button("Fork from Here", systemImage: "arrow.triangle.branch", action: onFork)
                        Divider()
                        Button("Delete Turn", systemImage: "trash", role: .destructive, action: onDelete)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Message actions")
            }
        }
        .padding(.vertical, -10)
    }
}

// MARK: - Assistant Action Footer

struct LCAgentAssistantActionFooter: View {
    let message: LCAgentMessage
    let copyableText: String
    let variantInfo: (activeIndex: Int, count: Int)?
    let isLatestAssistant: Bool
    let isRunning: Bool
    let turnUserMessageID: UUID?
    let availableModelsForRegenerate: [LCAgentModelOption]
    @Binding var showDetailsPopover: Bool
    @Binding var copyTick: Int
    @Binding var copied: Bool
    let onSelectVariant: (Int) -> Void
    let onRegenerateTurn: (UUID?, String?) -> Void
    let onSelectText: (String) -> Void
    let onForkSession: () -> Void
    let onDelete: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                leadingGroup
                Spacer(minLength: 4)
                trailingGroup
            }

            VStack(alignment: .leading, spacing: 0) {
                leadingGroup
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    trailingGroup
                }
            }
        }
        .popover(isPresented: $showDetailsPopover, arrowEdge: .bottom) {
            LCAgentTurnDetailsPopover(message: message)
                .presentationCompactAdaptation(.popover)
        }
    }

    private var leadingGroup: some View {
        HStack(spacing: 6) {
            if let variantInfo, variantInfo.count > 1 {
                LCAgentVersionPagerPill(
                    activeIndex: variantInfo.activeIndex,
                    count: variantInfo.count,
                    isDisabled: isRunning,
                    onSelect: onSelectVariant
                )
            }

            Button {
                showDetailsPopover = true
            } label: {
                HStack(spacing: 5) {
                    Text(LCAgentDisplayHelpers.formatTimeOnly(message.createdAt))
                    if let usage = message.usage, usage.totalTokens > 0 {
                        Text("·")
                        Text(LCAgentDisplayHelpers.formatTokenCount(usage.totalTokens))
                            .monospacedDigit()
                    }
                }
                .font(.caption2)
                .foregroundStyle(Color.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 4)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Turn details, \(LCAgentDisplayHelpers.formatTimeOnly(message.createdAt))")
        }
    }

    private var trailingGroup: some View {
        HStack(spacing: 0) {
            if !copyableText.isEmpty {
                Button {
                    UIPasteboard.general.string = copyableText
                    copyTick += 1
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(copied ? Color.green : Color.secondary)
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: copyTick)
                .accessibilityLabel(copied ? "Response copied" : "Copy response")
            }

            if isLatestAssistant && !isRunning {
                Button {
                    onRegenerateTurn(turnUserMessageID, nil)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Regenerate response")
            }

            Menu {
                if !copyableText.isEmpty {
                    ShareLink(item: copyableText) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }

                    Button("Select Text", systemImage: "text.cursor") {
                        onSelectText(copyableText)
                    }
                }

                if !isRunning && turnUserMessageID != nil && !availableModelsForRegenerate.isEmpty {
                    Menu("Regenerate with Model…", systemImage: "sparkles") {
                        ForEach(availableModelsForRegenerate) { model in
                            Button {
                                onRegenerateTurn(turnUserMessageID, model.id)
                            } label: {
                                if model.id == message.modelID {
                                    Label(model.displayName, systemImage: "checkmark")
                                } else {
                                    Text(model.displayName)
                                }
                            }
                        }
                    }
                }

                if !isRunning {
                    Button("Fork Session from Here", systemImage: "arrow.triangle.branch", action: onForkSession)
                }

                Button("Turn Details", systemImage: "info.circle") {
                    showDetailsPopover = true
                }

                if !isRunning {
                    Divider()
                    Button("Delete Turn", systemImage: "trash", role: .destructive, action: onDelete)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More response actions")
        }
    }
}
