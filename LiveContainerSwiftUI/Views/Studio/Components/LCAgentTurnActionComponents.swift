//
//  LCAgentTurnActionComponents.swift
//  LiveContainerSwiftUI
//
//  Turn version pager pill, collapsible turn file changes chip, and turn details popover.
//

import SwiftUI

// MARK: - Turn Version Pager Pill

struct LCAgentVersionPagerPill: View {
    let activeIndex: Int
    let count: Int
    let isDisabled: Bool
    let onSelect: (Int) -> Void

    var body: some View {
        let safeCount = max(1, count)
        let clampedIndex = min(max(0, activeIndex), safeCount - 1)
        let canStepBack = !isDisabled && clampedIndex > 0
        let canStepForward = !isDisabled && clampedIndex < safeCount - 1

        HStack(spacing: 0) {
            Button {
                guard canStepBack else { return }
                onSelect(clampedIndex - 1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(canStepBack ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(minWidth: 34, minHeight: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canStepBack)
            .accessibilityLabel("Previous response version")

            Text("\(clampedIndex + 1)/\(safeCount)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(Color.secondary)
                .fixedSize()
                .accessibilityLabel("Version \(clampedIndex + 1) of \(safeCount)")

            Button {
                guard canStepForward else { return }
                onSelect(clampedIndex + 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(canStepForward ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(minWidth: 34, minHeight: 34)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canStepForward)
            .accessibilityLabel("Next response version")
        }
        .background {
            Capsule()
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .sensoryFeedback(.selection, trigger: clampedIndex)
    }
}

// MARK: - Collapsible Turn File Changes Chip

struct LCAgentTurnChangesChip: View {
    let changes: [LCAgentFileChangeSummary]
    let onOpenSessionChanges: () -> Void
    let onOpenFileDiff: (LCAgentFileChangeSummary) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @State private var isExpanded = false

    private struct DeduplicatedEntry: Identifiable {
        var id: String { filePath }
        let filePath: String
        let editCount: Int
        let additions: Int
        let deletions: Int
        let representativeChange: LCAgentFileChangeSummary
    }

    private var deduplicatedEntries: [DeduplicatedEntry] {
        var editsByPath: [String: [LCAgentFileChangeSummary]] = [:]
        var orderedPaths: [String] = []

        for change in changes {
            if editsByPath[change.filePath] == nil {
                orderedPaths.append(change.filePath)
            }
            editsByPath[change.filePath, default: []].append(change)
        }

        return orderedPaths.compactMap { path -> DeduplicatedEntry? in
            guard let edits = editsByPath[path], let latest = edits.last else { return nil }
            let additions = edits.reduce(0) { $0 + $1.addedLines }
            let deletions = edits.reduce(0) { $0 + $1.removedLines }
            return DeduplicatedEntry(
                filePath: path,
                editCount: edits.count,
                additions: additions,
                deletions: deletions,
                representativeChange: latest
            )
        }
    }

    var body: some View {
        let entries = deduplicatedEntries
        let totalAdditions = entries.reduce(0) { $0 + $1.additions }
        let totalDeletions = entries.reduce(0) { $0 + $1.deletions }
        let addColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)
        let delColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme)

        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    if reduceMotion {
                        isExpanded.toggle()
                    } else {
                        withAnimation(.snappy(duration: 0.2)) {
                            isExpanded.toggle()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.badge.gearshape")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)

                        Text("Edited ^[\(entries.count) file](inflect: true)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)

                        Text("·")
                            .font(.caption)
                            .foregroundStyle(Color.secondary)

                        Text("+\(totalAdditions)")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(addColor)
                            .fixedSize()

                        Text("−\(totalDeletions)")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(delColor)
                            .fixedSize()

                        Spacer(minLength: 4)

                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                            .accessibilityHidden(true)
                    }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edited \(entries.count) \(entries.count == 1 ? "file" : "files"), plus \(totalAdditions), minus \(totalDeletions)")
                .accessibilityHint(isExpanded ? "Collapses edited file list." : "Expands edited file list.")

                if isExpanded {
                    Divider()
                        .opacity(0.5)

                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(entries) { entry in
                            Button {
                                onOpenFileDiff(entry.representativeChange)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.text")
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                        .accessibilityHidden(true)

                                    Text(LCAgentDisplayHelpers.fileDisplayName(for: entry.filePath))
                                        .font(.caption.monospaced().weight(.medium))
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    if entry.editCount > 1 {
                                        Text("\(entry.editCount)×")
                                            .font(.caption2.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(Color.secondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background {
                                                Capsule()
                                                    .fill(Color.primary.opacity(0.06))
                                            }
                                    }

                                    Spacer(minLength: 4)

                                    HStack(spacing: 4) {
                                        Text("+\(entry.additions)")
                                            .foregroundStyle(addColor)
                                        Text("−\(entry.deletions)")
                                            .foregroundStyle(delColor)
                                    }
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .fixedSize()

                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(Color.secondary.opacity(0.6))
                                        .accessibilityHidden(true)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 38)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open diff for \(LCAgentDisplayHelpers.fileDisplayName(for: entry.filePath))")
                        }

                        Divider()
                            .opacity(0.5)

                        Button(action: onOpenSessionChanges) {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.text.magnifyingglass")
                                    .font(.caption.weight(.semibold))
                                    .accessibilityHidden(true)
                                Text("View All Changes")
                                    .font(.caption.weight(.semibold))
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .accessibilityHidden(true)
                            }
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 40)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            }
        }
    }
}

// MARK: - Turn Details Popover

struct LCAgentTurnDetailsPopover: View {
    let message: LCAgentMessage

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: message.provider?.systemImage ?? "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("Turn Details")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                Spacer(minLength: 4)
            }

            VStack(alignment: .leading, spacing: 6) {
                if let provider = message.provider {
                    detailRow(label: "Provider", value: provider.displayName)
                }

                if let modelID = LCAgentDisplayHelpers.nonEmpty(message.modelID) {
                    detailRow(label: "Model", value: modelID)
                }

                detailRow(
                    label: "Timestamp",
                    value: LCAgentDisplayHelpers.formatTimestamp(message.createdAt)
                )

                if let usage = message.usage {
                    Divider()
                        .padding(.vertical, 2)

                    detailRow(label: "Input Tokens", value: usage.inputTokens.formatted())
                    detailRow(label: "Output Tokens", value: usage.outputTokens.formatted())

                    let cachedRead = max(usage.cacheReadTokens, usage.cachedTokens)
                    if cachedRead > 0 {
                        detailRow(
                            label: "Cached Tokens",
                            value: cachedRead.formatted(),
                            valueTint: .green
                        )
                    }

                    if usage.cacheWriteTokens > 0 {
                        detailRow(label: "Cache Write", value: usage.cacheWriteTokens.formatted())
                    }

                    if usage.reasoningTokens > 0 {
                        detailRow(label: "Reasoning Tokens", value: usage.reasoningTokens.formatted())
                    }

                    detailRow(label: "Total Tokens", value: usage.totalTokens.formatted())

                    if let costUSD = usage.costUSD, costUSD > 0 {
                        detailRow(label: "Est. Cost", value: String(format: "$%.4f", costUSD))
                    }
                }
            }
        }
        .padding(14)
        .frame(minWidth: 230, idealWidth: 265, maxWidth: 320)
    }

    private func detailRow(
        label: String,
        value: String,
        valueTint: Color = .primary
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(Color.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(valueTint)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
