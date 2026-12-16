//
//  LCAgentChatView.swift
//  LiveContainerSwiftUI
//
//  Liquid Glass AI Agent chat workspace: session & provider header bar,
//  structured message bubbles with paired tool call cards, inline unified
//  diffs, live streaming text/thinking/write previews, interactive ask_user
//  cards, interrupted/failed turn recovery, queued steering chips, and a
//  floating Liquid Glass composer with quick context attachment pills.
//

import SwiftUI
import UIKit

private struct LCAgentComposerAttachment: Identifiable, Equatable, Hashable {
    let id: String
    let label: String
    let systemImage: String
    let contextPayload: String
}

struct LCAgentChatView: View {
    var onOpenFileInIDE: ((String) -> Void)? = nil

    @EnvironmentObject private var sharedModel: SharedModel
    private let manager = LCAgentSessionManager.shared

    @State private var composerText = ""
    @State private var attachments: [LCAgentComposerAttachment] = []
    @State private var showSessionsSheet = false
    @State private var showCheckpointsSheet = false
    @State private var showReviewSheet = false
    @State private var showSettingsSheet = false
    @State private var showDumpPickerSheet = false
    @FocusState private var isComposerFocused: Bool

    var body: some View {
        let thread = LCAgentDisplayHelpers.unwrapThread(manager.currentThread)
        let activeProject = manager.projects.first { $0.id == manager.activeProjectId }
        let needsAPIKey = manager.config.activeProvider.requiresAPIKey
            && !LCAgentKeychain.hasAPIKey(for: manager.config.activeProvider)

        VStack(spacing: 0) {
            LCAgentChatHeaderBar(
                sessionTitle: thread?.title ?? "New Session",
                providerName: manager.config.activeProvider.displayName,
                modelID: manager.config.selectedModelID,
                activeProjectName: activeProject?.name,
                totalTokens: (thread?.totalInputTokens ?? 0) + (thread?.totalOutputTokens ?? 0),
                reviewFindingsCount: manager.reviewFindings.count,
                needsConfiguration: needsAPIKey,
                onOpenSessions: { showSessionsSheet = true },
                onOpenCheckpoints: { showCheckpointsSheet = true },
                onOpenReview: { showReviewSheet = true },
                onOpenSettings: { showSettingsSheet = true },
                onNewSession: {
                    manager.createNewSession(projectId: manager.activeProjectId)
                }
            )

            LCAgentTranscriptScrollView(
                messages: thread?.messages ?? [],
                fileChanges: thread?.fileChanges ?? [],
                isRunning: manager.isRunning,
                phaseText: manager.phaseText,
                detailText: manager.detailText,
                liveText: manager.liveText,
                liveThinking: manager.liveThinking,
                liveWritePreview: manager.liveWritePreview,
                pendingQuestions: manager.pendingQuestions,
                wasInterrupted: thread?.wasInterrupted ?? false,
                lastError: thread?.lastError,
                needsConfiguration: needsAPIKey,
                onSelectStarterPrompt: { prompt in
                    composerText = prompt
                    isComposerFocused = true
                },
                onOpenSettings: { showSettingsSheet = true },
                onOpenFileInIDE: onOpenFileInIDE,
                onSubmitQuestionAnswers: { answers in
                    manager.submitQuestionAnswers(answers)
                },
                onResumeInterrupted: {
                    manager.resumeInterruptedRun()
                },
                onRetryLastTurn: {
                    manager.retryLastFailedTurn()
                }
            )

            LCAgentComposerBar(
                text: $composerText,
                isFocused: $isComposerFocused,
                attachments: attachments,
                queuedSteers: manager.queuedSteers,
                isRunning: manager.isRunning,
                hasActiveDebugApp: sharedModel.activeDebugManager != nil,
                activeDebugAppName: sharedModel.activeDebugApp?.displayName,
                activeProject: activeProject,
                onToggleDebugContext: toggleDebugAppAttachment,
                onPickDump: { showDumpPickerSheet = true },
                onToggleProjectContext: toggleActiveProjectAttachment,
                onRemoveAttachment: removeAttachment,
                onRemoveQueuedSteer: { index in
                    manager.removeQueuedSteer(at: index)
                },
                onSend: sendOrSteerPrompt,
                onCancel: {
                    manager.cancelRun()
                }
            )
        }
        .sheet(isPresented: $showSessionsSheet) {
            LCAgentSessionHistorySheet()
        }
        .sheet(isPresented: $showCheckpointsSheet) {
            LCAgentCheckpointSheet()
        }
        .sheet(isPresented: $showReviewSheet) {
            LCAgentReviewSheet()
        }
        .sheet(isPresented: $showSettingsSheet) {
            LCAgentSettingsView()
        }
        .sheet(isPresented: $showDumpPickerSheet) {
            LCAgentDumpContextPickerSheet { entry in
                addDumpAttachment(entry)
            }
        }
        .onAppear {
            consumeInitialPromptIfNeeded()
        }
        .onChange(of: sharedModel.studioInitialPrompt) { _, _ in
            consumeInitialPromptIfNeeded()
        }
    }

    // MARK: - Composer Actions

    private func sendOrSteerPrompt() {
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let payloads = attachments.map(\.contextPayload)
        composerText = ""
        attachments.removeAll()
        isComposerFocused = false

        manager.sendPrompt(trimmed, contextAttachments: payloads)
    }

    private func toggleDebugAppAttachment() {
        let id = "context.debug.active"
        if let existingIndex = attachments.firstIndex(where: { $0.id == id }) {
            attachments.remove(at: existingIndex)
            return
        }
        guard let debugManager = sharedModel.activeDebugManager else { return }
        let appName = sharedModel.activeDebugApp?.displayName ?? "Running Guest App"
        let bundleId = sharedModel.activeDebugApp?.bundleIdentifier ?? ""
        let pid = debugManager.telemetryStore.pid
        let payload = "Active Debug Studio App: \(appName) (bundleId=\(bundleId), pid=\(pid), connected=\(debugManager.isConnected)). Use debug_* tools to inspect its live logs, network traffic, view hierarchy, or runtime."
        attachments.append(
            LCAgentComposerAttachment(
                id: id,
                label: appName,
                systemImage: "ladybug.fill",
                contextPayload: payload
            )
        )
    }

    private func toggleActiveProjectAttachment() {
        guard let project = manager.projects.first(where: { $0.id == manager.activeProjectId }) else { return }
        let id = "context.project.\(project.id)"
        if let existingIndex = attachments.firstIndex(where: { $0.id == id }) {
            attachments.remove(at: existingIndex)
            return
        }
        let payload = "Active Studio Project: \(project.name) (id=\(project.id), bundleId=\(project.bundleIdentifier), sdk=\(project.sdkVersion))."
        attachments.append(
            LCAgentComposerAttachment(
                id: id,
                label: project.name,
                systemImage: "folder.fill",
                contextPayload: payload
            )
        )
    }

    private func addDumpAttachment(_ entry: LCDumpIndexEntry) {
        let id = "context.dump.\(entry.dumpId)"
        guard !attachments.contains(where: { $0.id == id }) else { return }
        let bundleId = entry.bundleIdentifier.isEmpty ? "unknown" : entry.bundleIdentifier
        let payload = "Attached Binary Dump: \(entry.displayName) (dumpId=\(entry.dumpId), bundleId=\(bundleId), targets=\(entry.targetCount), objcClasses=\(entry.totalObjCClasses), swiftTypes=\(entry.totalSwiftTypes)). Use dump_* tools to query symbols, headers, and strings."
        attachments.append(
            LCAgentComposerAttachment(
                id: id,
                label: entry.displayName,
                systemImage: "cpu.fill",
                contextPayload: payload
            )
        )
    }

    private func removeAttachment(_ id: String) {
        attachments.removeAll { $0.id == id }
    }

    private func consumeInitialPromptIfNeeded() {
        guard let prompt = sharedModel.studioInitialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty else {
            return
        }
        sharedModel.studioInitialPrompt = nil

        let hasCredentials = !manager.config.activeProvider.requiresAPIKey
            || LCAgentKeychain.hasAPIKey(for: manager.config.activeProvider)
        if hasCredentials && !manager.isRunning {
            manager.sendPrompt(prompt, contextAttachments: [])
        } else {
            composerText = prompt
            isComposerFocused = true
        }
    }
}

// MARK: - Chat Header Bar

private struct LCAgentChatHeaderBar: View {
    let sessionTitle: String
    let providerName: String
    let modelID: String
    let activeProjectName: String?
    let totalTokens: Int
    let reviewFindingsCount: Int
    let needsConfiguration: Bool
    let onOpenSessions: () -> Void
    let onOpenCheckpoints: () -> Void
    let onOpenReview: () -> Void
    let onOpenSettings: () -> Void
    let onNewSession: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpenSettings) {
                HStack(spacing: 6) {
                    Image(systemName: needsConfiguration ? "key.fill" : "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(needsConfiguration ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(modelID)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 4) {
                            Text(providerName)
                            if let activeProjectName, !activeProjectName.isEmpty {
                                Text("·")
                                Text(activeProjectName)
                            }
                            if totalTokens > 0 {
                                Text("·")
                                Text(formatTokenCount(totalTokens))
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Model \(modelID) on \(providerName)")
            .accessibilityHint("Opens Agent provider and model settings.")

            Spacer(minLength: 4)

            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 4) {
                    Button(action: onOpenSessions) {
                        Image(systemName: "clock")
                            .font(.subheadline)
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Session History")

                    Button(action: onOpenCheckpoints) {
                        Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                            .font(.subheadline)
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Workspace Checkpoints")

                    Button(action: onOpenReview) {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "checkmark.shield")
                                .font(.subheadline)
                                .frame(width: 30, height: 30)
                            if reviewFindingsCount > 0 {
                                Circle()
                                    .fill(Color.orange)
                                    .frame(width: 7, height: 7)
                                    .offset(x: -3, y: 4)
                            }
                        }
                    }
                    .accessibilityLabel(reviewFindingsCount > 0 ? "Fresh-Eyes Review, \(reviewFindingsCount) findings" : "Fresh-Eyes Review")

                    Button(action: onNewSession) {
                        Image(systemName: "square.and.pencil")
                            .font(.subheadline)
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("New Agent Session")
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .glassEffect(.regular, in: .capsule)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func formatTokenCount(_ tokens: Int) -> String {
        if tokens >= 1_000_000 {
            return String(format: "%.1fM tok", Double(tokens) / 1_000_000.0)
        }
        if tokens >= 1_000 {
            return String(format: "%.1fk tok", Double(tokens) / 1_000.0)
        }
        return "\(tokens) tok"
    }
}

// MARK: - Transcript Scroll Area

private struct LCAgentTranscriptScrollView: View {
    let messages: [LCAgentMessage]
    let fileChanges: [LCAgentFileChangeSummary]
    let isRunning: Bool
    let phaseText: String
    let detailText: String
    let liveText: String
    let liveThinking: String
    let liveWritePreview: LCAgentLiveWritePreview?
    let pendingQuestions: [LCAgentQuestion]
    let wasInterrupted: Bool
    let lastError: String?
    let needsConfiguration: Bool
    let onSelectStarterPrompt: (String) -> Void
    let onOpenSettings: () -> Void
    let onOpenFileInIDE: ((String) -> Void)?
    let onSubmitQuestionAnswers: ([String: String]) -> Void
    let onResumeInterrupted: () -> Void
    let onRetryLastTurn: () -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if messages.isEmpty && !isRunning {
                        LCAgentWelcomeEmptyState(
                            needsConfiguration: needsConfiguration,
                            onOpenSettings: onOpenSettings,
                            onSelectPrompt: onSelectStarterPrompt
                        )
                    } else {
                        LCAgentMessageHistorySection(
                            messages: messages,
                            fileChanges: fileChanges,
                            onOpenFileInIDE: onOpenFileInIDE
                        )
                    }

                    if isRunning {
                        LCAgentLiveStreamingCard(
                            phaseText: phaseText,
                            detailText: detailText,
                            liveText: liveText,
                            liveThinking: liveThinking,
                            liveWritePreview: liveWritePreview
                        )
                    }

                    if !pendingQuestions.isEmpty {
                        LCAgentQuestionCard(
                            questions: pendingQuestions,
                            onSubmit: onSubmitQuestionAnswers
                        )
                    }

                    if !isRunning && (wasInterrupted || LCAgentDisplayHelpers.nonEmpty(lastError) != nil) {
                        LCAgentInterruptedBanner(
                            title: wasInterrupted ? "Run Interrupted" : "Last Turn Failed",
                            detail: lastError ?? "The previous run stopped before finishing. You can resume or retry.",
                            showResume: wasInterrupted,
                            onResume: onResumeInterrupted,
                            onRetry: onRetryLastTurn
                        )
                    }

                    Color.clear
                        .frame(height: 12)
                        .id("agent-transcript-bottom")
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: messages.count) { _, _ in
                scrollToBottom(proxy)
            }
            .onChange(of: liveText.count) { _, _ in
                if isRunning {
                    scrollToBottom(proxy, animated: false)
                }
            }
            .onChange(of: pendingQuestions.count) { _, count in
                if count > 0 {
                    scrollToBottom(proxy)
                }
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool = true) {
        if animated {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo("agent-transcript-bottom", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("agent-transcript-bottom", anchor: .bottom)
        }
    }
}

// MARK: - Welcome Empty State

private struct LCAgentWelcomeEmptyState: View {
    let needsConfiguration: Bool
    let onOpenSettings: () -> Void
    let onSelectPrompt: (String) -> Void

    private static let starterPrompts: [(title: String, icon: String, prompt: String)] = [
        ("Inspect Debug App", "ladybug.fill", "Inspect the currently active Debug Studio app's recent network traffic and console logs for errors."),
        ("Explore Binary Dump", "cpu.fill", "List available binary dumps and summarize the main ObjC classes and Swift types in the newest dump."),
        ("Create Swift Project", "hammer.fill", "Create a new Studio project and scaffold a clean SwiftUI view with Liquid Glass styling."),
        ("Audit Project Code", "checkmark.shield.fill", "Review the files in the active Studio project and suggest any fixes for Swift 6 concurrency or edge cases.")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)

                Text("LiveContainer Studio Agent")
                    .font(.title3.weight(.bold))

                Text("Analyze binary dumps, inspect live Debug Studio apps, edit Studio projects with APFS checkpoints, and run fresh-eyes code reviews.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 8)

            if needsConfiguration {
                HStack(spacing: 12) {
                    Image(systemName: "key.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Configure a Provider")
                            .font(.subheadline.weight(.semibold))
                        Text("Add an API key, connect a local endpoint, or switch to Apple On-Device.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Setup", action: onOpenSettings)
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                }
                .padding(12)
                .glassEffect(.regular, in: .rect(cornerRadius: 16))
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Quick Prompts")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ForEach(Self.starterPrompts, id: \.title) { item in
                    Button {
                        onSelectPrompt(item.prompt)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.icon)
                                .font(.subheadline)
                                .foregroundStyle(.tint)
                                .frame(width: 22)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text(item.prompt)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        .padding(12)
                        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 16))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Message History Section (Isolated from High-Frequency Token Streaming)

private struct LCAgentMessageHistorySection: View {
    let messages: [LCAgentMessage]
    let fileChanges: [LCAgentFileChangeSummary]
    let onOpenFileInIDE: ((String) -> Void)?

    var body: some View {
        let resultsByCallID = buildToolResultLookup()
        let matchedIDs = buildPairedToolUseIDs()

        ForEach(messages) { message in
            LCAgentMessageRow(
                message: message,
                toolResultsByCallID: resultsByCallID,
                pairedToolUseIDs: matchedIDs
            )
        }

        if !fileChanges.isEmpty {
            LCAgentFileChangesSection(
                changes: fileChanges,
                onOpenFileInIDE: onOpenFileInIDE
            )
        }
    }

    private func buildToolResultLookup() -> [String: LCAgentToolResultPayload] {
        var lookup: [String: LCAgentToolResultPayload] = [:]
        for message in messages {
            for block in message.blocks {
                if case .toolResult(let payload) = block {
                    lookup[payload.toolUseId] = payload
                }
            }
        }
        return lookup
    }

    private func buildPairedToolUseIDs() -> Set<String> {
        var ids = Set<String>()
        for message in messages {
            for block in message.blocks {
                if case .toolUse(let call) = block {
                    ids.insert(call.id)
                }
            }
        }
        return ids
    }
}

// MARK: - Message Row (Unary Container for LazyVStack Fast Path)

private struct LCAgentMessageRow: View {
    let message: LCAgentMessage
    let toolResultsByCallID: [String: LCAgentToolResultPayload]
    let pairedToolUseIDs: Set<String>

    var body: some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 8) {
            switch message.role {
            case .user:
                let text = message.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    LCAgentUserBubble(text: text, createdAt: message.createdAt)
                }
            case .assistant:
                LCAgentAssistantMessageBody(
                    blocks: message.blocks,
                    createdAt: message.createdAt,
                    usage: message.usage,
                    toolResultsByCallID: toolResultsByCallID
                )
            case .tool:
                let unpairedResults: [LCAgentToolResultPayload] = message.blocks.compactMap { block in
                    if case .toolResult(let payload) = block, !pairedToolUseIDs.contains(payload.toolUseId) {
                        return payload
                    }
                    return nil
                }
                ForEach(unpairedResults) { payload in
                    LCAgentToolCallCard(
                        toolName: payload.name,
                        summary: payload.isError ? "Tool error" : "Tool result",
                        argumentsText: "",
                        outputText: payload.content,
                        isRunning: false,
                        isError: payload.isError,
                        durationSeconds: nil
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }
}

private struct LCAgentUserBubble: View {
    let text: String
    let createdAt: Date

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(text)
                .font(.body)
                .foregroundStyle(.white)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.accentColor)
                }
                .frame(maxWidth: 320, alignment: .trailing)

            Text(LCAgentDisplayHelpers.formatTimeOnly(createdAt))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.trailing, 4)
        }
    }
}

private struct LCAgentAssistantMessageBody: View {
    let blocks: [LCAgentContentBlock]
    let createdAt: Date
    let usage: LCAgentTokenUsage?
    let toolResultsByCallID: [String: LCAgentToolResultPayload]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks.enumerated(), id: \.offset) { _, block in
                switch block {
                case .thinking(let thought):
                    let trimmed = thought.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        LCAgentThinkingCard(thinkingText: trimmed, isStreaming: false)
                    }
                case .text(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        LCAgentAssistantTextCard(text: trimmed)
                    }
                case .toolUse(let call):
                    let result = toolResultsByCallID[call.id]
                    LCAgentToolCallCard(
                        toolName: call.name,
                        summary: toolCallSummary(call: call, result: result),
                        argumentsText: call.inputJSON,
                        outputText: result?.content,
                        isRunning: result == nil,
                        isError: result?.isError ?? false,
                        durationSeconds: nil
                    )
                    if let base64 = result?.imageBase64,
                       let data = Data(base64Encoded: base64),
                       let uiImage = UIImage(data: data) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFit()
                            .frame(maxHeight: 240)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                case .toolResult:
                    EmptyView()
                }
            }

            HStack(spacing: 8) {
                Text(LCAgentDisplayHelpers.formatTimeOnly(createdAt))
                if let usage, usage.totalTokens > 0 {
                    Text("·")
                    Text("\(usage.inputTokens) in / \(usage.outputTokens) out")
                        .monospacedDigit()
                }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            .padding(.leading, 4)
        }
    }

    private func toolCallSummary(call: LCAgentToolCall, result: LCAgentToolResultPayload?) -> String {
        if let args = call.decodedArguments() {
            if let path = args["path"]?.stringValue ?? args["file_path"]?.stringValue {
                return path
            }
            if let query = args["query"]?.stringValue ?? args["pattern"]?.stringValue {
                return query
            }
            if let dumpId = args["dump_id"]?.stringValue ?? args["dumpId"]?.stringValue {
                return dumpId
            }
        }
        if let result {
            return result.isError ? "Failed" : "Completed"
        }
        return "Running…"
    }
}

private struct LCAgentAssistantTextCard: View {
    let text: String

    var body: some View {
        Group {
            if let markdown = try? AttributedString(
                markdown: text,
                options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            ) {
                Text(markdown)
            } else {
                Text(text)
            }
        }
        .font(.body)
        .foregroundStyle(.primary)
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.secondary.opacity(0.10))
        }
        .contextMenu {
            Button("Copy Response", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = text
            }
        }
    }
}

// MARK: - Inline File Changes Section

private struct LCAgentFileChangesSection: View {
    let changes: [LCAgentFileChangeSummary]
    let onOpenFileInIDE: ((String) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("Edited Files (\(changes.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            ForEach(changes) { change in
                LCAgentDiffCard(
                    filePath: change.filePath,
                    additions: change.addedLines,
                    deletions: change.removedLines,
                    unifiedDiff: change.diffPreview,
                    onOpenInIDE: onOpenFileInIDE.map { open in
                        { open(change.filePath) }
                    }
                )
            }
        }
    }
}

// MARK: - Live Streaming Card

private struct LCAgentLiveStreamingCard: View {
    let phaseText: String
    let detailText: String
    let liveText: String
    let liveThinking: String
    let liveWritePreview: LCAgentLiveWritePreview?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text(phaseText.isEmpty ? "Working…" : phaseText)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if !detailText.isEmpty {
                        Text(detailText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))

            if !liveThinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                LCAgentThinkingCard(thinkingText: liveThinking, isStreaming: true)
            }

            if let preview = liveWritePreview {
                LCAgentLiveWriteCard(
                    toolName: preview.toolName,
                    filePath: preview.filePath,
                    lineCount: preview.lineCount,
                    byteCount: preview.byteCount,
                    tailLines: preview.tailLines
                )
            }

            if !liveText.isEmpty {
                LCAgentAssistantTextCard(text: liveText)
            }
        }
    }
}

// MARK: - Floating Liquid Glass Composer

private struct LCAgentComposerBar: View {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    let attachments: [LCAgentComposerAttachment]
    let queuedSteers: [String]
    let isRunning: Bool
    let hasActiveDebugApp: Bool
    let activeDebugAppName: String?
    let activeProject: LCStudioProjectInfo?
    let onToggleDebugContext: () -> Void
    let onPickDump: () -> Void
    let onToggleProjectContext: () -> Void
    let onRemoveAttachment: (String) -> Void
    let onRemoveQueuedSteer: (Int) -> Void
    let onSend: () -> Void
    let onCancel: () -> Void

    private var hasText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !queuedSteers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(queuedSteers.enumerated(), id: \.offset) { index, steer in
                            LCAgentQueuedSteerChip(text: steer) {
                                onRemoveQueuedSteer(index)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }

            let dumpAttachments = attachments.filter { $0.id.hasPrefix("context.dump.") }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if hasActiveDebugApp {
                        let isAttached = attachments.contains { $0.id == "context.debug.active" }
                        LCAgentQuickContextPill(
                            title: activeDebugAppName ?? "Active Debug App",
                            systemImage: "ladybug.fill",
                            isSelected: isAttached,
                            action: onToggleDebugContext
                        )
                    }

                    LCAgentQuickContextPill(
                        title: "Pick Dump",
                        systemImage: "cpu.fill",
                        isSelected: !dumpAttachments.isEmpty,
                        action: onPickDump
                    )

                    if let activeProject {
                        let isAttached = attachments.contains { $0.id == "context.project.\(activeProject.id)" }
                        LCAgentQuickContextPill(
                            title: activeProject.name,
                            systemImage: "folder.fill",
                            isSelected: isAttached,
                            action: onToggleProjectContext
                        )
                    }

                    ForEach(dumpAttachments) { attachment in
                        HStack(spacing: 4) {
                            Image(systemName: attachment.systemImage)
                                .font(.caption2)
                                .accessibilityHidden(true)
                            Text(attachment.label)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                            Button {
                                onRemoveAttachment(attachment.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption2)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(attachment.label) context")
                        }
                        .foregroundStyle(.tint)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background {
                            Capsule()
                                .fill(Color.accentColor.opacity(0.14))
                        }
                    }
                }
                .padding(.horizontal, 14)
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextField(
                    isRunning ? "Queue steering note for active run…" : "Ask Studio Agent…",
                    text: $text,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.body)
                .lineLimit(1...5)
                .focused(isFocused)
                .submitLabel(.send)
                .onSubmit {
                    if hasText {
                        onSend()
                    }
                }
                .padding(.leading, 6)
                .padding(.vertical, 4)

                if isRunning {
                    if hasText {
                        Button(action: onSend) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.subheadline.weight(.bold))
                                .frame(width: 32, height: 32)
                        }
                        .buttonStyle(.glassProminent)
                        .clipShape(Circle())
                        .accessibilityLabel("Queue Steering Message")
                    }

                    Button(action: onCancel) {
                        Image(systemName: "stop.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background {
                                Circle()
                                    .fill(Color.red)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop Agent Run")
                } else {
                    Button(action: onSend) {
                        Image(systemName: "arrow.up")
                            .font(.subheadline.weight(.bold))
                            .frame(width: 32, height: 32)
                    }
                    .buttonStyle(.glassProminent)
                    .clipShape(Circle())
                    .disabled(!hasText)
                    .accessibilityLabel("Send Message")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
        .padding(.top, 6)
    }
}

private struct LCAgentQuickContextPill: View {
    let title: String
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background {
                Capsule()
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.10))
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) context")
        .accessibilityValue(isSelected ? "Attached" : "Not attached")
    }
}

// MARK: - Dump Picker Sheet for Context Attachment

private struct LCAgentDumpContextPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let dumpStore = LCDumpStore.shared
    let onSelect: (LCDumpIndexEntry) -> Void

    var body: some View {
        NavigationStack {
            List {
                if dumpStore.entries.isEmpty {
                    ContentUnavailableView(
                        "No Saved Dumps",
                        systemImage: "cpu",
                        description: Text("Switch to the Dumps tab in Studio to create an organized binary dump first.")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    ForEach(dumpStore.entries, id: \.dumpId) { entry in
                        Button {
                            onSelect(entry)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.displayName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                HStack(spacing: 6) {
                                    if !entry.bundleIdentifier.isEmpty {
                                        Text(entry.bundleIdentifier)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Text("·")
                                    Text("\(entry.totalObjCClasses) ObjC / \(entry.totalSwiftTypes) Swift")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Attach Binary Dump")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
            }
            .task {
                if dumpStore.entries.isEmpty {
                    await dumpStore.reloadIndex()
                }
            }
        }
    }
}
