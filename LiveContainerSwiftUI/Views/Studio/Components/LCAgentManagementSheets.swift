//
//  LCAgentManagementSheets.swift
//  LiveContainerSwiftUI
//
//  Session history sheet, APFS checkpoint sheet, and fresh-eyes code review sheet.
//

import SwiftUI

// MARK: - Session History Sheet

struct LCAgentSessionHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    @State private var pendingRenameSession: LCAgentSessionSummary?
    @State private var renameTitleDraft = ""
    @State private var pendingDeleteSession: LCAgentSessionSummary?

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
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingDeleteSession = session
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }

                            Button {
                                renameTitleDraft = session.title
                                pendingRenameSession = session
                            } label: {
                                Label("Rename", systemImage: "pencil")
                            }
                            .tint(.blue)
                        }
                        .contextMenu {
                            Button {
                                renameTitleDraft = session.title
                                pendingRenameSession = session
                            } label: {
                                Label("Rename Session", systemImage: "pencil")
                            }

                            Button(role: .destructive) {
                                pendingDeleteSession = session
                            } label: {
                                Label("Delete Session", systemImage: "trash")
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
            .alert("Rename Session", item: $pendingRenameSession) { session in
                TextField("Session title", text: $renameTitleDraft)
                Button("Save") {
                    let trimmed = renameTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        manager.renameSession(id: session.id, title: trimmed)
                    }
                }
                .disabled(renameTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Enter a new title for this conversation.")
            }
            .confirmationDialog(
                "Delete Session?",
                item: $pendingDeleteSession,
                titleVisibility: .visible
            ) { session in
                Button(
                    "Delete \"\(session.title.isEmpty ? "Untitled Session" : session.title)\"",
                    role: .destructive
                ) {
                    manager.deleteSession(id: session.id)
                }
                Button("Cancel", role: .cancel) {}
            } message: { session in
                Text("This permanently removes the conversation (^[\(session.messageCount) message](inflect: true)) from LiveContainer Studio.")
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
                        Text("^[\(messageCount) message](inflect: true)")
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
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isActive ? .isSelected : [])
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
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            TextField("Checkpoint label (optional)", text: $newLabel)
                                .textFieldStyle(.plain)
                            Button {
                                createCheckpoint()
                            } label: {
                                Text("Snapshot")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .disabled(manager.activeProjectId == nil)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            TextField("Checkpoint label (optional)", text: $newLabel)
                                .textFieldStyle(.plain)
                            Button {
                                createCheckpoint()
                            } label: {
                                Text("Snapshot")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .buttonSizing(.flexible)
                            .disabled(manager.activeProjectId == nil)
                        }
                    }
                } header: {
                    Text("Create Workspace Snapshot")
                } footer: {
                    Text(
                        manager.activeProjectId == nil
                            ? "Select or create a Studio project first to create an APFS snapshot."
                            : "Creates a fast APFS copy-on-write snapshot of the active Studio project so you can safely roll back agent edits."
                    )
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
                                isRestoreDisabled: manager.isRunning,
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
    let isRestoreDisabled: Bool
    let onRestore: () -> Void

    private var metadataView: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.subheadline.weight(.semibold))
                .lineLimit(2)
            HStack(spacing: 6) {
                Text(LCAgentDisplayHelpers.formatTimestamp(createdAt))
                if fileCount > 0 {
                    Text("·")
                    Text("^[\(fileCount) file](inflect: true)")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                metadataView
                Spacer(minLength: 8)
                Button("Restore", action: onRestore)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(isRestoreDisabled)
            }

            VStack(alignment: .leading, spacing: 8) {
                metadataView
                Button("Restore", action: onRestore)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .buttonSizing(.flexible)
                    .disabled(isRestoreDisabled)
            }
        }
        .frame(minHeight: 44)
    }
}

// MARK: - Fresh-Eyes Code Review Sheet

struct LCAgentReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let manager = LCAgentSessionManager.shared

    var body: some View {
        let selectedCount = manager.reviewFindings.filter(\.isSelected).count
        let hasFileChanges = !manager.currentThread.fileChanges.isEmpty

        NavigationStack {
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
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !manager.reviewFindings.isEmpty {
                    ViewThatFits(in: .horizontal) {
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
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .disabled(selectedCount == 0 || manager.isRunning)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("\(selectedCount) selected")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Button {
                                manager.fixSelectedReviewFindings()
                                dismiss()
                            } label: {
                                Label("Fix Selected", systemImage: "wand.and.stars")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                            .buttonSizing(.flexible)
                            .disabled(selectedCount == 0 || manager.isRunning)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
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
                    .disabled(manager.isReviewing || manager.isRunning || !hasFileChanges)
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
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(severity) finding: \(title)")
        .accessibilityValue(isSelected ? "Selected" : "Not selected")
        .accessibilityHint("Toggles whether this finding is included in Fix Selected.")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func locationLabel(filePath: String, line: Int?) -> String {
        let name = LCAgentDisplayHelpers.fileDisplayName(for: filePath)
        if let line, line > 0 {
            return "\(name):\(line)"
        }
        return name
    }
}
