//
//  LCAgentSessionChangesSheet.swift
//  LiveContainerSwiftUI
//
//  Native iOS 27 sheets for reviewing session-wide file edits (grouped by file
//  or chronologically by turn with 1-tap APFS checkpoint revert) and partial
//  text selection on agent messages.
//

import SwiftUI
import UIKit

// MARK: - Grouping & Navigation Models

private enum LCAgentSessionChangesGrouping: String, CaseIterable, Identifiable {
    case byFile
    case byTurn

    var id: String { rawValue }

    var title: String {
        switch self {
        case .byFile:
            return "By File"
        case .byTurn:
            return "By Turn"
        }
    }
}

private enum LCAgentSessionChangesRoute: Hashable {
    case fileDiff(filePath: String)
    case turnFileDiff(changeID: UUID)
}

private struct LCAgentFileChangeGroup: Identifiable {
    var id: String { filePath }
    let filePath: String
    let edits: [LCAgentFileChangeSummary]
    let totalAdditions: Int
    let totalDeletions: Int
    let latestTimestamp: Date

    var combinedUnifiedDiff: String {
        if edits.count == 1, let single = edits.first {
            return single.diffPreview
        }
        return edits.enumerated().map { index, edit in
            let header = "# Edit \(index + 1) · \(LCAgentDisplayHelpers.formatTimeOnly(edit.timestamp))"
            return "\(header)\n\(edit.diffPreview)"
        }.joined(separator: "\n\n")
    }
}

private struct LCAgentTurnChangeGroup: Identifiable {
    let id: String
    let turnNumber: Int
    let turnUserMessageID: UUID?
    let turnPrompt: String
    let timestamp: Date
    let checkpointID: UUID?
    let changes: [LCAgentFileChangeSummary]
    let totalAdditions: Int
    let totalDeletions: Int

    var uniqueFileCount: Int {
        Set(changes.map(\.filePath)).count
    }
}

// MARK: - Session Changes Sheet

struct LCAgentSessionChangesSheet: View {
    var initialSelectedFilePath: String? = nil
    var onOpenFileInIDE: ((String) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.lcAgentOpenFileInBuilder) private var envOpenFileInBuilder
    private let manager = LCAgentSessionManager.shared

    @State private var groupingMode: LCAgentSessionChangesGrouping = .byFile
    @State private var navigationPath: [LCAgentSessionChangesRoute] = []
    @State private var didApplyInitialRoute = false
    @State private var pendingRevertTurn: LCAgentTurnChangeGroup? = nil
    @State private var revertingTurnID: String? = nil
    @State private var revertStatusBanner: String? = nil
    @State private var revertErrorMessage: String? = nil
    @State private var revertSuccessTick = 0

    private var openInBuilderAction: ((String) -> Void)? {
        let handler = onOpenFileInIDE ?? envOpenFileInBuilder
        guard let handler else { return nil }
        return { path in
            dismiss()
            handler(path)
        }
    }

    private var allChanges: [LCAgentFileChangeSummary] {
        manager.currentThread.fileChanges
    }

    private var fileGroups: [LCAgentFileChangeGroup] {
        var editsByPath: [String: [LCAgentFileChangeSummary]] = [:]
        var orderedPaths: [String] = []

        for change in allChanges {
            if editsByPath[change.filePath] == nil {
                orderedPaths.append(change.filePath)
            }
            editsByPath[change.filePath, default: []].append(change)
        }

        return orderedPaths.compactMap { path -> LCAgentFileChangeGroup? in
            guard let edits = editsByPath[path], !edits.isEmpty else { return nil }
            let additions = edits.reduce(0) { $0 + $1.addedLines }
            let deletions = edits.reduce(0) { $0 + $1.removedLines }
            let latest = edits.map(\.timestamp).max() ?? Date.distantPast
            return LCAgentFileChangeGroup(
                filePath: path,
                edits: edits,
                totalAdditions: additions,
                totalDeletions: deletions,
                latestTimestamp: latest
            )
        }
        .sorted { lhs, rhs in
            if lhs.latestTimestamp != rhs.latestTimestamp {
                return lhs.latestTimestamp > rhs.latestTimestamp
            }
            return lhs.filePath.localizedStandardCompare(rhs.filePath) == .orderedAscending
        }
    }

    private var turnGroups: [LCAgentTurnChangeGroup] {
        var userMessagesByID: [UUID: LCAgentMessage] = [:]
        for message in manager.currentThread.messages where message.role == .user {
            userMessagesByID[message.id] = message
        }

        var orderedKeys: [String] = []
        var grouped: [String: [LCAgentFileChangeSummary]] = [:]
        var turnUserIDByKey: [String: UUID?] = [:]

        for change in allChanges {
            let key: String
            if let turnID = change.turnUserMessageID {
                key = turnID.uuidString
            } else if let checkpointID = change.checkpointID {
                key = "checkpoint-\(checkpointID.uuidString)"
            } else {
                key = "earlier-edits"
            }

            if grouped[key] == nil {
                orderedKeys.append(key)
                turnUserIDByKey[key] = change.turnUserMessageID
            }
            grouped[key, default: []].append(change)
        }

        return orderedKeys.enumerated().compactMap { index, key -> LCAgentTurnChangeGroup? in
            guard let edits = grouped[key], !edits.isEmpty else { return nil }
            let turnUserID = turnUserIDByKey[key] ?? nil
            let userMessage = turnUserID.flatMap { userMessagesByID[$0] }
            let promptText = LCAgentDisplayHelpers.nonEmpty(userMessage?.displayText)
                ?? (turnUserID == nil ? "Earlier Session Edits" : "Turn \(index + 1)")
            let timestamp = userMessage?.createdAt ?? edits.first?.timestamp ?? Date()
            let checkpointID = edits.compactMap(\.checkpointID).first
            let additions = edits.reduce(0) { $0 + $1.addedLines }
            let deletions = edits.reduce(0) { $0 + $1.removedLines }

            return LCAgentTurnChangeGroup(
                id: key,
                turnNumber: index + 1,
                turnUserMessageID: turnUserID,
                turnPrompt: promptText,
                timestamp: timestamp,
                checkpointID: checkpointID,
                changes: edits,
                totalAdditions: additions,
                totalDeletions: deletions
            )
        }
    }

    private var totalAdditions: Int {
        allChanges.reduce(0) { $0 + $1.addedLines }
    }

    private var totalDeletions: Int {
        allChanges.reduce(0) { $0 + $1.removedLines }
    }

    var body: some View {
        let groupsByFile = fileGroups
        let groupsByTurn = turnGroups

        NavigationStack(path: $navigationPath) {
            List {
                if allChanges.isEmpty {
                    ContentUnavailableView(
                        "No File Changes Yet",
                        systemImage: "doc.badge.gearshape",
                        description: Text("Files created or edited by the Studio Agent in this session will appear here.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    Section {
                        LCAgentSessionChangesSummaryCard(
                            uniqueFileCount: groupsByFile.count,
                            totalEditCount: allChanges.count,
                            additions: totalAdditions,
                            deletions: totalDeletions
                        )
                    }

                    if let revertStatusBanner {
                        Section {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.green)
                                    .accessibilityHidden(true)
                                Text(revertStatusBanner)
                                    .font(.subheadline)
                                    .foregroundStyle(Color.primary)
                            }
                        }
                    }

                    Section {
                        Picker("Group Changes", selection: $groupingMode) {
                            ForEach(LCAgentSessionChangesGrouping.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowBackground(Color.clear)
                    }

                    switch groupingMode {
                    case .byFile:
                        byFileSections(groupsByFile)
                    case .byTurn:
                        byTurnSections(groupsByTurn)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Session Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
            }
            .navigationDestination(for: LCAgentSessionChangesRoute.self) { route in
                destinationView(for: route, groupsByFile: groupsByFile)
            }
            .confirmationDialog(
                "Revert to Checkpoint?",
                item: $pendingRevertTurn,
                titleVisibility: .visible
            ) { turn in
                Button("Revert Workspace", role: .destructive) {
                    Task { await revertTurn(turn) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { turn in
                Text("This restores workspace files to the APFS checkpoint captured before Turn \(turn.turnNumber) (\(LCAgentDisplayHelpers.formatTimestamp(turn.timestamp))).")
            }
            .alert("Revert Failed", item: $revertErrorMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .sensoryFeedback(.success, trigger: revertSuccessTick)
            .onAppear {
                guard !didApplyInitialRoute else { return }
                didApplyInitialRoute = true
                if let targetPath = LCAgentDisplayHelpers.nonEmpty(initialSelectedFilePath),
                   groupsByFile.contains(where: { $0.filePath == targetPath }) {
                    navigationPath = [.fileDiff(filePath: targetPath)]
                }
            }
        }
    }

    @ViewBuilder
    private func byFileSections(_ groups: [LCAgentFileChangeGroup]) -> some View {
        Section {
            ForEach(groups) { group in
                NavigationLink(value: LCAgentSessionChangesRoute.fileDiff(filePath: group.filePath)) {
                    LCAgentSessionChangedFileRow(
                        filePath: group.filePath,
                        editCount: group.edits.count,
                        additions: group.totalAdditions,
                        deletions: group.totalDeletions
                    )
                }
            }
        } header: {
            Text("^[\(groups.count) File](inflect: true)")
        }
    }

    @ViewBuilder
    private func byTurnSections(_ groups: [LCAgentTurnChangeGroup]) -> some View {
        ForEach(groups) { group in
            Section {
                LCAgentTurnGroupHeaderRow(
                    group: group,
                    isRevertDisabled: manager.isRunning || revertingTurnID != nil,
                    isReverting: revertingTurnID == group.id,
                    onRequestRevert: {
                        pendingRevertTurn = group
                    }
                )

                ForEach(group.changes) { change in
                    NavigationLink(value: LCAgentSessionChangesRoute.turnFileDiff(changeID: change.id)) {
                        LCAgentSessionChangedFileRow(
                            filePath: change.filePath,
                            editCount: 1,
                            additions: change.addedLines,
                            deletions: change.removedLines
                        )
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    Text("Turn \(group.turnNumber)")
                    Text("·")
                    Text(LCAgentDisplayHelpers.formatTimeOnly(group.timestamp))
                }
            }
        }
    }

    @ViewBuilder
    private func destinationView(
        for route: LCAgentSessionChangesRoute,
        groupsByFile: [LCAgentFileChangeGroup]
    ) -> some View {
        switch route {
        case .fileDiff(let filePath):
            if let group = groupsByFile.first(where: { $0.filePath == filePath }) {
                LCAgentSessionFileDiffDetailView(
                    filePath: group.filePath,
                    edits: group.edits,
                    combinedUnifiedDiff: group.combinedUnifiedDiff,
                    onOpenInBuilder: openInBuilderAction
                )
            } else {
                ContentUnavailableView(
                    "Diff Unavailable",
                    systemImage: "doc.questionmark",
                    description: Text("No recorded edits were found for \(LCAgentDisplayHelpers.fileDisplayName(for: filePath)).")
                )
            }

        case .turnFileDiff(let changeID):
            if let change = allChanges.first(where: { $0.id == changeID }) {
                LCAgentSessionFileDiffDetailView(
                    filePath: change.filePath,
                    edits: [change],
                    combinedUnifiedDiff: change.diffPreview,
                    onOpenInBuilder: openInBuilderAction
                )
            } else {
                ContentUnavailableView(
                    "Diff Unavailable",
                    systemImage: "doc.questionmark",
                    description: Text("This file change entry is no longer present in the session.")
                )
            }
        }
    }

    private func revertTurn(_ turn: LCAgentTurnChangeGroup) async {
        guard let checkpointID = turn.checkpointID, revertingTurnID == nil else { return }
        revertingTurnID = turn.id
        defer { revertingTurnID = nil }

        do {
            let resultMessage = try await manager.revertTurnCheckpoint(checkpointID: checkpointID)
            revertStatusBanner = LCAgentDisplayHelpers.nonEmpty(resultMessage)
                ?? "Reverted workspace to checkpoint for Turn \(turn.turnNumber)."
            revertSuccessTick += 1
        } catch {
            revertErrorMessage = error.localizedDescription
        }
    }
}

// MARK: - Summary Header Card

private struct LCAgentSessionChangesSummaryCard: View {
    let uniqueFileCount: Int
    let totalEditCount: Int
    let additions: Int
    let deletions: Int

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let addColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)
        let delColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme)

        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 12) {
                summaryTitleBlock
                Spacer(minLength: 8)
                statsBlock(addColor: addColor, delColor: delColor)
            }

            VStack(alignment: .leading, spacing: 10) {
                summaryTitleBlock
                statsBlock(addColor: addColor, delColor: delColor)
            }
        }
        .padding(.vertical, 4)
    }

    private var summaryTitleBlock: some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.badge.gearshape")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("^[\(uniqueFileCount) file](inflect: true) changed")
                    .font(.headline)
                    .foregroundStyle(Color.primary)

                if totalEditCount > uniqueFileCount {
                    Text("^[\(totalEditCount) edit](inflect: true) in this session")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                } else {
                    Text("Across this session")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
            }
        }
    }

    private func statsBlock(addColor: Color, delColor: Color) -> some View {
        VStack(alignment: .trailing, spacing: 5) {
            HStack(spacing: 8) {
                Text("+\(additions)")
                    .font(.subheadline.monospacedDigit().weight(.bold))
                    .foregroundStyle(addColor)
                Text("−\(deletions)")
                    .font(.subheadline.monospacedDigit().weight(.bold))
                    .foregroundStyle(delColor)
            }
            LCAgentRichDiffChangeMeter(additions: additions, deletions: deletions)
        }
        .fixedSize()
    }
}

// MARK: - File & Turn Rows

private struct LCAgentSessionChangedFileRow: View {
    let filePath: String
    let editCount: Int
    let additions: Int
    let deletions: Int

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let addColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)
        let delColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme)

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                fileLabelBlock
                Spacer(minLength: 6)
                trailingStatsBlock(addColor: addColor, delColor: delColor)
            }

            VStack(alignment: .leading, spacing: 6) {
                fileLabelBlock
                trailingStatsBlock(addColor: addColor, delColor: delColor)
            }
        }
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(LCAgentDisplayHelpers.fileDisplayName(for: filePath)), \(additions) additions, \(deletions) deletions")
    }

    private var fileLabelBlock: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if editCount > 1 {
                        LCAgentBadgePill("\(editCount) edits", tint: .accentColor)
                    }
                }

                if filePath.contains("/") {
                    Text(filePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private func trailingStatsBlock(addColor: Color, delColor: Color) -> some View {
        HStack(spacing: 6) {
            Text("+\(additions)")
                .font(.caption.monospacedDigit().weight(.bold))
                .foregroundStyle(addColor)
            Text("−\(deletions)")
                .font(.caption.monospacedDigit().weight(.bold))
                .foregroundStyle(delColor)
            LCAgentRichDiffChangeMeter(additions: additions, deletions: deletions)
        }
        .fixedSize()
    }
}

private struct LCAgentTurnGroupHeaderRow: View {
    let group: LCAgentTurnChangeGroup
    let isRevertDisabled: Bool
    let isReverting: Bool
    let onRequestRevert: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let addColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .green, colorScheme: colorScheme)
        let delColor = LCAgentDisplayHelpers.adaptiveBadgeForeground(for: .red, colorScheme: colorScheme)

        VStack(alignment: .leading, spacing: 8) {
            Text(group.turnPrompt)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.primary)
                .lineLimit(2)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    turnStats(addColor: addColor, delColor: delColor)
                    Spacer(minLength: 6)
                    if group.checkpointID != nil {
                        revertButton(flexible: false)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    turnStats(addColor: addColor, delColor: delColor)
                    if group.checkpointID != nil {
                        revertButton(flexible: true)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func turnStats(addColor: Color, delColor: Color) -> some View {
        HStack(spacing: 6) {
            Text("^[\(group.uniqueFileCount) file](inflect: true)")
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.secondary)
            Text("·")
                .font(.caption)
                .foregroundStyle(Color.secondary)
            Text("+\(group.totalAdditions)")
                .font(.caption.monospacedDigit().weight(.bold))
                .foregroundStyle(addColor)
            Text("−\(group.totalDeletions)")
                .font(.caption.monospacedDigit().weight(.bold))
                .foregroundStyle(delColor)
        }
        .fixedSize()
    }

    private func revertButton(flexible: Bool) -> some View {
        Button(action: onRequestRevert) {
            if isReverting {
                ProgressView()
                    .controlSize(.small)
            } else {
                Label("Revert to Checkpoint", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(.orange)
        .buttonSizing(flexible ? .flexible : .automatic)
        .disabled(isRevertDisabled)
        .accessibilityLabel("Revert workspace to checkpoint before Turn \(group.turnNumber)")
    }
}

// MARK: - Full Diff Detail View

private struct LCAgentSessionFileDiffDetailView: View {
    let filePath: String
    let edits: [LCAgentFileChangeSummary]
    let combinedUnifiedDiff: String
    let onOpenInBuilder: ((String) -> Void)?

    @State private var copyTick = 0
    @State private var copiedDiff = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if edits.count == 1, let single = edits.first {
                    LCAgentRichDiffView(
                        unifiedDiff: single.diffPreview,
                        filePath: filePath,
                        isClosed: true,
                        showsHeader: true,
                        collapseThreshold: 600,
                        collapsedPreviewCount: 400,
                        onOpenInBuilder: onOpenInBuilder
                    )
                } else {
                    ForEach(Array(edits.enumerated()), id: \.element.id) { index, edit in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 6) {
                                Text("Edit \(index + 1) of \(edits.count)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(Color.secondary)
                                Text("·")
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                                Text(LCAgentDisplayHelpers.formatTimeOnly(edit.timestamp))
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 4)

                            LCAgentRichDiffView(
                                unifiedDiff: edit.diffPreview,
                                filePath: filePath,
                                isClosed: true,
                                showsHeader: true,
                                collapseThreshold: 400,
                                collapsedPreviewCount: 250,
                                onOpenInBuilder: onOpenInBuilder
                            )
                        }
                    }
                }
            }
            .padding(14)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(LCAgentDisplayHelpers.fileDisplayName(for: filePath))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    UIPasteboard.general.string = combinedUnifiedDiff
                    copiedDiff = true
                    copyTick += 1
                } label: {
                    Label(copiedDiff ? "Copied" : "Copy Diff", systemImage: copiedDiff ? "checkmark" : "doc.on.doc")
                }
                .sensoryFeedback(.success, trigger: copyTick)
                .accessibilityLabel(copiedDiff ? "Diff copied" : "Copy full diff")

                if let onOpenInBuilder {
                    Button {
                        onOpenInBuilder(filePath)
                    } label: {
                        Label("Open in Builder", systemImage: "hammer.fill")
                    }
                    .accessibilityLabel("Open \(LCAgentDisplayHelpers.fileDisplayName(for: filePath)) in Builder")
                }
            }
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copiedDiff = false
        }
    }
}

// MARK: - Selectable Message Text Sheet

struct LCAgentMessageTextSelectionSheet: View {
    let text: String
    var title: String = "Select Text"

    @Environment(\.dismiss) private var dismiss
    @State private var copyTick = 0
    @State private var copiedAll = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Touch and hold to select any portion of this message.", systemImage: "text.cursor")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)

                    Text(text)
                        .font(.body)
                        .foregroundStyle(Color.primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        UIPasteboard.general.string = text
                        copiedAll = true
                        copyTick += 1
                    } label: {
                        Label(
                            copiedAll ? "Copied" : "Copy All",
                            systemImage: copiedAll ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .sensoryFeedback(.success, trigger: copyTick)
                    .disabled(text.isEmpty)
                    .accessibilityLabel(copiedAll ? "Copied all text" : "Copy all text")
                }
            }
            .task(id: copyTick) {
                guard copyTick > 0 else { return }
                try? await Task.sleep(for: .seconds(1.8))
                copiedAll = false
            }
        }
    }
}
