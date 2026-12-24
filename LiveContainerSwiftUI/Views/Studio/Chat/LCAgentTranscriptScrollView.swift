//
//  LCAgentTranscriptScrollView.swift
//  LiveContainerSwiftUI
//
//  Smart auto-follow transcript scroll view, thread scroll body, isolated
//  zero-jank live streaming section, and adaptive welcome empty state.
//

import SwiftUI
import UIKit

// MARK: - Smart Auto-Follow Transcript Scroll Area

struct LCAgentTranscriptScrollView<ComposerContent: View>: View {
    let threadID: UUID
    let hasCompletedInitialLoad: Bool
    let messages: [LCAgentMessage]
    let isRunning: Bool
    let isIncognito: Bool
    let pendingQuestions: [LCAgentQuestion]
    let wasInterrupted: Bool
    let lastError: String?
    let lastErrorKind: LCAgentErrorKind?
    let needsConfiguration: Bool
    let activeProject: LCStudioProjectInfo?
    let activeDebugAppName: String?
    let latestDumpName: String?
    let availableModelsForRegenerate: [LCAgentModelOption]
    let turnVariantInfo: (UUID) -> (activeIndex: Int, count: Int)?
    let turnFileChanges: (UUID) -> [LCAgentFileChangeSummary]

    let onExitIncognito: () -> Void
    let onSelectStarterPrompt: (String) -> Void
    let onOpenSettings: () -> Void
    let onOpenModelSwitcher: () -> Void
    let onNewSession: () -> Void
    let onOpenDump: ((String) -> Void)?
    let onPreviewImage: (UIImage, String?) -> Void
    let onEditMessage: (UUID, String) -> Void
    let onRegenerateTurn: (UUID?, String?) -> Void
    let onSelectTurnVariant: (UUID, Int) -> Void
    let onForkSession: (UUID) -> Void
    let onSelectMessageText: (String) -> Void
    let onOpenSessionChanges: () -> Void
    let onOpenFileDiff: (LCAgentFileChangeSummary) -> Void
    let onDeleteTurn: (UUID) -> Void
    let onSubmitQuestionAnswers: ([String: String]) -> Void
    let onCancelQuestion: () -> Void
    let onResumeInterrupted: () -> Void
    let onRetryLastTurn: () -> Void
    let onDismissError: () -> Void
    @ViewBuilder let composerContent: () -> ComposerContent

    var body: some View {
        Group {
            if !hasCompletedInitialLoad {
                VStack {
                    Spacer(minLength: 0)
                    ProgressView()
                        .controlSize(.regular)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LCAgentThreadScrollBody(
                    messages: messages,
                    isRunning: isRunning,
                    pendingQuestions: pendingQuestions,
                    wasInterrupted: wasInterrupted,
                    lastError: lastError,
                    lastErrorKind: lastErrorKind,
                    needsConfiguration: needsConfiguration,
                    activeProject: activeProject,
                    activeDebugAppName: activeDebugAppName,
                    latestDumpName: latestDumpName,
                    availableModelsForRegenerate: availableModelsForRegenerate,
                    turnVariantInfo: turnVariantInfo,
                    turnFileChanges: turnFileChanges,
                    onSelectStarterPrompt: onSelectStarterPrompt,
                    onOpenSettings: onOpenSettings,
                    onOpenModelSwitcher: onOpenModelSwitcher,
                    onNewSession: onNewSession,
                    onOpenDump: onOpenDump,
                    onPreviewImage: onPreviewImage,
                    onEditMessage: onEditMessage,
                    onRegenerateTurn: onRegenerateTurn,
                    onSelectTurnVariant: onSelectTurnVariant,
                    onForkSession: onForkSession,
                    onSelectMessageText: onSelectMessageText,
                    onOpenSessionChanges: onOpenSessionChanges,
                    onOpenFileDiff: onOpenFileDiff,
                    onDeleteTurn: onDeleteTurn,
                    onSubmitQuestionAnswers: onSubmitQuestionAnswers,
                    onCancelQuestion: onCancelQuestion,
                    onResumeInterrupted: onResumeInterrupted,
                    onRetryLastTurn: onRetryLastTurn,
                    onDismissError: onDismissError
                )
                .id(threadID)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if isIncognito {
                LCAgentIncognitoBannerView(onExit: onExitIncognito)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
                    .overlay(alignment: .bottom) {
                        Divider()
                            .opacity(0.35)
                    }
            }
        }
        .safeAreaBar(edge: .bottom, spacing: 0) {
            composerContent()
        }
    }
}

private struct LCAgentThreadScrollBody: View {
    let messages: [LCAgentMessage]
    let isRunning: Bool
    let pendingQuestions: [LCAgentQuestion]
    let wasInterrupted: Bool
    let lastError: String?
    let lastErrorKind: LCAgentErrorKind?
    let needsConfiguration: Bool
    let activeProject: LCStudioProjectInfo?
    let activeDebugAppName: String?
    let latestDumpName: String?
    let availableModelsForRegenerate: [LCAgentModelOption]
    let turnVariantInfo: (UUID) -> (activeIndex: Int, count: Int)?
    let turnFileChanges: (UUID) -> [LCAgentFileChangeSummary]

    let onSelectStarterPrompt: (String) -> Void
    let onOpenSettings: () -> Void
    let onOpenModelSwitcher: () -> Void
    let onNewSession: () -> Void
    let onOpenDump: ((String) -> Void)?
    let onPreviewImage: (UIImage, String?) -> Void
    let onEditMessage: (UUID, String) -> Void
    let onRegenerateTurn: (UUID?, String?) -> Void
    let onSelectTurnVariant: (UUID, Int) -> Void
    let onForkSession: (UUID) -> Void
    let onSelectMessageText: (String) -> Void
    let onOpenSessionChanges: () -> Void
    let onOpenFileDiff: (LCAgentFileChangeSummary) -> Void
    let onDeleteTurn: (UUID) -> Void
    let onSubmitQuestionAnswers: ([String: String]) -> Void
    let onCancelQuestion: () -> Void
    let onResumeInterrupted: () -> Void
    let onRetryLastTurn: () -> Void
    let onDismissError: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    @State private var visibleWindowLimit = 60
    @State private var isFollowingBottom = true
    @State private var isNearBottom = true
    @State private var isUserInteracting = false
    @State private var lastAutoScrollAt: Date = .distantPast

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if messages.isEmpty && !isRunning {
                    LCAgentWelcomeEmptyState(
                        needsConfiguration: needsConfiguration,
                        activeProject: activeProject,
                        activeDebugAppName: activeDebugAppName,
                        latestDumpName: latestDumpName,
                        onOpenSettings: onOpenSettings,
                        onSelectPrompt: onSelectStarterPrompt
                    )
                } else {
                    LCAgentMessageHistorySection(
                        messages: messages,
                        visibleWindowLimit: $visibleWindowLimit,
                        isRunning: isRunning,
                        availableModelsForRegenerate: availableModelsForRegenerate,
                        turnVariantInfo: turnVariantInfo,
                        turnFileChanges: turnFileChanges,
                        onOpenDump: onOpenDump,
                        onPreviewImage: onPreviewImage,
                        onEditMessage: onEditMessage,
                        onRegenerateTurn: onRegenerateTurn,
                        onSelectTurnVariant: onSelectTurnVariant,
                        onForkSession: onForkSession,
                        onSelectMessageText: onSelectMessageText,
                        onOpenSessionChanges: onOpenSessionChanges,
                        onOpenFileDiff: onOpenFileDiff,
                        onDeleteTurn: onDeleteTurn
                    )
                }

                // Isolated leaf view observing high-frequency live streaming properties
                LCAgentLiveStreamingSection(
                    isFollowingBottom: isFollowingBottom,
                    onAutoFollowTick: {
                        if isFollowingBottom {
                            scrollToBottomImmediately(throttle: true)
                        }
                    }
                )

                if !pendingQuestions.isEmpty {
                    LCAgentQuestionCard(
                        questions: pendingQuestions,
                        onSubmit: onSubmitQuestionAnswers,
                        onCancel: onCancelQuestion
                    )
                }

                if !isRunning && (wasInterrupted || LCAgentDisplayHelpers.nonEmpty(lastError) != nil) {
                    LCAgentInterruptedBanner(
                        title: wasInterrupted ? "Run Interrupted" : "Last Turn Failed",
                        detail: lastError ?? "The previous run stopped before finishing. You can resume or retry.",
                        errorKind: lastErrorKind,
                        showResume: wasInterrupted,
                        onResume: onResumeInterrupted,
                        onRetry: onRetryLastTurn,
                        onOpenSettings: onOpenSettings,
                        onSwitchModel: onOpenModelSwitcher,
                        onNewSession: onNewSession,
                        onDismiss: onDismissError
                    )
                }

                Color.clear
                    .frame(height: 12)
            }
            .padding(.horizontal, 14)
            .padding(.top, 6)
        }
        .scrollPosition($scrollPosition)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .scrollDismissesKeyboard(.interactively)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.visibleRect.maxY >= geometry.contentSize.height - 48
        } action: { _, nearBottom in
            isNearBottom = nearBottom
            if nearBottom {
                isFollowingBottom = true
            } else if isUserInteracting {
                isFollowingBottom = false
            }
        }
        .onScrollPhaseChange { _, newPhase in
            switch newPhase {
            case .interacting:
                isUserInteracting = true
                if !isNearBottom {
                    isFollowingBottom = false
                }
            case .decelerating:
                if !isNearBottom {
                    isFollowingBottom = false
                }
            case .idle:
                isUserInteracting = false
                if isNearBottom {
                    isFollowingBottom = true
                }
            default:
                break
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !isFollowingBottom && (!messages.isEmpty || isRunning) {
                Button {
                    isFollowingBottom = true
                    if reduceMotion {
                        scrollToBottomImmediately()
                    } else {
                        withAnimation(.snappy(duration: 0.25)) {
                            scrollPosition.scrollTo(edge: .bottom)
                        }
                    }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 44, height: 44)
                        .glassEffect(.regular.interactive(), in: .circle)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, 14)
                .padding(.bottom, 10)
                .transition(reduceMotion ? .opacity : .scale(scale: 0.85).combined(with: .opacity))
                .accessibilityLabel("Jump to latest message")
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: isFollowingBottom)
        .onChange(of: messages.count) { oldCount, newCount in
            if oldCount > 0 && newCount > oldCount && isFollowingBottom {
                scrollToBottomImmediately()
            }
        }
        .onChange(of: isRunning) { wasRunning, isNowRunning in
            if wasRunning && !isNowRunning && isFollowingBottom {
                scrollToBottomImmediately()
            }
        }
        .onChange(of: pendingQuestions.count) { _, count in
            if count > 0 {
                isFollowingBottom = true
                scrollToBottomImmediately()
            }
        }
    }

    private func scrollToBottomImmediately(throttle: Bool = false) {
        let now = Date()
        if throttle {
            guard now.timeIntervalSince(lastAutoScrollAt) >= 0.08 else { return }
        }
        lastAutoScrollAt = now

        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            scrollPosition.scrollTo(edge: .bottom)
        }
    }
}

// MARK: - Isolated Live Streaming Leaf Section (Zero Jank)

private struct LCAgentLiveStreamingSection: View {
    private let manager = LCAgentSessionManager.shared

    let isFollowingBottom: Bool
    let onAutoFollowTick: () -> Void

    var body: some View {
        if manager.isRunning {
            let startedAt = manager.runStartedAt ?? Date()
            let turnIndex = max(1, manager.currentTurnIndex)
            let maxTurns = max(1, manager.config.maxTurns)

            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.top, 2)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(manager.phaseText.isEmpty ? "Working…" : manager.phaseText)
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 4)

                            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                                Text("\(LCAgentDisplayHelpers.formatElapsed(from: startedAt, to: context.date)) · \(maxTurns > 0 ? "Turn \(turnIndex)/\(maxTurns)" : "Turn \(turnIndex)")")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                            }
                        }

                        if !manager.detailText.isEmpty {
                            Text(manager.detailText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 0.8)
                }

                if !manager.liveThinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    LCAgentThinkingCard(thinkingText: manager.liveThinking, isStreaming: true)
                }

                if let preview = manager.liveWritePreview {
                    LCAgentLiveWriteCard(
                        toolName: preview.toolName,
                        filePath: preview.filePath,
                        lineCount: preview.lineCount,
                        byteCount: preview.byteCount,
                        tailLines: preview.tailLines
                    )
                }

                if !manager.liveText.isEmpty {
                    LCAgentAssistantTextCard(text: manager.liveText)
                }
            }
            .onChange(of: manager.phaseText) { _, _ in
                if isFollowingBottom {
                    onAutoFollowTick()
                }
            }
            .onChange(of: manager.liveText.count) { _, _ in
                if isFollowingBottom {
                    onAutoFollowTick()
                }
            }
            .onChange(of: manager.liveWritePreview?.lineCount ?? 0) { _, _ in
                if isFollowingBottom {
                    onAutoFollowTick()
                }
            }
            .onChange(of: manager.liveThinking.count) { _, _ in
                if isFollowingBottom {
                    onAutoFollowTick()
                }
            }
        }
    }
}

// MARK: - Adaptive Welcome Empty State

private struct LCAgentWelcomeEmptyState: View {
    let needsConfiguration: Bool
    let activeProject: LCStudioProjectInfo?
    let activeDebugAppName: String?
    let latestDumpName: String?
    let onOpenSettings: () -> Void
    let onSelectPrompt: (String) -> Void

    private struct StarterPromptItem: Identifiable {
        let id: String
        let title: String
        let icon: String
        let prompt: String
    }

    private var adaptiveStarterPrompts: [StarterPromptItem] {
        var items: [StarterPromptItem] = []

        if let debugName = LCAgentDisplayHelpers.nonEmpty(activeDebugAppName) {
            items.append(
                StarterPromptItem(
                    id: "debug-active",
                    title: "Inspect \(debugName)",
                    icon: "ladybug.fill",
                    prompt: "Inspect \(debugName)'s live console logs, recent network traffic, and current UI hierarchy for errors or slow requests."
                )
            )
        } else {
            items.append(
                StarterPromptItem(
                    id: "debug-general",
                    title: "Inspect Debug App",
                    icon: "ladybug.fill",
                    prompt: "Inspect the currently active Debug Studio app's recent network traffic and console logs for errors."
                )
            )
        }

        if let project = activeProject {
            items.append(
                StarterPromptItem(
                    id: "project-audit",
                    title: "Audit \(project.name)",
                    icon: "checkmark.shield.fill",
                    prompt: "Review the source files in \(project.name) for Swift 6 strict concurrency issues, crashes, or UI polish improvements."
                )
            )
        } else {
            items.append(
                StarterPromptItem(
                    id: "project-create",
                    title: "Create SwiftUI Project",
                    icon: "hammer.fill",
                    prompt: "Create a new Studio project and scaffold a clean iOS 27 SwiftUI app with Liquid Glass navigation chrome."
                )
            )
        }

        if let dumpName = LCAgentDisplayHelpers.nonEmpty(latestDumpName) {
            items.append(
                StarterPromptItem(
                    id: "dump-latest",
                    title: "Analyze \(dumpName) Dump",
                    icon: "cpu.fill",
                    prompt: "Summarize the key ObjC classes, Swift types, and interesting API surfaces in the \(dumpName) binary dump."
                )
            )
        } else {
            items.append(
                StarterPromptItem(
                    id: "dump-general",
                    title: "Explore Binary Dumps",
                    icon: "cpu.fill",
                    prompt: "List available binary dumps and summarize the main ObjC classes and Swift types in the newest dump."
                )
            )
        }

        if activeProject != nil {
            items.append(
                StarterPromptItem(
                    id: "project-build",
                    title: "Build & Fix \(activeProject?.name ?? "Project")",
                    icon: "wrench.and.screwdriver.fill",
                    prompt: "Build the active Studio project, diagnose any compiler or linker errors, and fix them cleanly."
                )
            )
        }

        return items
    }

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
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "key.fill")
                            .font(.title3)
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Configure Provider / API Key")
                                .font(.headline)
                            Text("Add credentials for Anthropic, OpenAI, Gemini, AWS Bedrock, Azure OpenAI, xAI, Groq, Mistral, DeepSeek, or OpenRouter—connect a local Ollama / LM Studio endpoint, or switch to Apple On-Device (no API key needed).")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Button(action: onOpenSettings) {
                        Label("Open Provider Settings", systemImage: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .buttonSizing(.flexible)
                }
                .padding(14)
                .background {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Quick Prompts")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ForEach(adaptiveStarterPrompts) { item in
                    Button {
                        onSelectPrompt(item.prompt)
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: item.icon)
                                .font(.subheadline)
                                .foregroundStyle(.tint)
                                .frame(width: 24)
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
                        .frame(minHeight: 56)
                        .background {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.vertical, 4)
    }
}
