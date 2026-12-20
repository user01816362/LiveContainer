//
//  LCAgentChatView.swift
//  LiveContainerSwiftUI
//
//  Liquid Glass AI Agent chat workspace: native iOS 27 NavigationStack toolbar
//  chrome, isolated zero-jank live streaming section with elapsed timer, smart
//  auto-follow scroll with floating Liquid Glass Jump-to-Latest pill, structured
//  Markdown & syntax-highlighted responses, off-main cached multimodal image
//  attachments & debug screenshot capture, interactive ask_user cards,
//  contextual recovery banners, message actions, and a floating Liquid Glass
//  composer hosted via safeAreaInset.
//

import ImageIO
import PhotosUI
import SwiftUI
import UIKit

private struct LCAgentComposerAttachment: Identifiable, Equatable, Hashable {
    let id: String
    let label: String
    let systemImage: String
    let contextPayload: String
}

private struct LCAgentEditMessageDraft: Identifiable {
    let id: UUID
    let originalText: String
}

private struct LCAgentTextSelectionDraft: Identifiable {
    let id = UUID()
    let text: String
}

private struct LCAgentIndexedBlock: Identifiable {
    let id: String
    let block: LCAgentContentBlock
}

private struct LCAgentImageBlockItem: Identifiable {
    let id: String
    let dataBase64: String
    let mimeType: String
    let caption: String?
}

// MARK: - Presentation Mode

enum LCAgentChatPresentationMode: Sendable {
    case fullSheet
    case floatingOverlay
}

// MARK: - Main Chat View

struct LCAgentChatView: View {
    var onOpenFileInIDE: ((String) -> Void)? = nil
    var onOpenDump: ((String) -> Void)? = nil
    var presentationMode: LCAgentChatPresentationMode = .fullSheet

    init(
        onOpenFileInIDE: ((String) -> Void)? = nil,
        onOpenDump: ((String) -> Void)? = nil,
        presentationMode: LCAgentChatPresentationMode = .fullSheet
    ) {
        self.onOpenFileInIDE = onOpenFileInIDE
        self.onOpenDump = onOpenDump
        self.presentationMode = presentationMode
    }

    init(_ onOpenFileInIDE: @escaping (String) -> Void) {
        self.onOpenFileInIDE = onOpenFileInIDE
        self.onOpenDump = nil
        self.presentationMode = .fullSheet
    }

    @EnvironmentObject private var sharedModel: SharedModel
    private let manager = LCAgentSessionManager.shared
    private let dumpStore = LCDumpStore.shared
    private let voiceController = LCAgentVoiceInputController.shared
    private let overlayManager = LCAgentOverlayManager.shared

    private static let maxImageAttachments = 6
    private static let chatVoiceOwnerID = "chat_view"

    @State private var composerText = ""
    @State private var voiceBaseDraft = ""
    @State private var attachments: [LCAgentComposerAttachment] = []
    @State private var imageAttachments: [LCAgentImageAttachment] = []
    @State private var attachedMentions: [LCAgentContextMention] = []
    @State private var activeInvokedSkill: LCAgentSkillMetadata?
    @State private var slashSuggestions: [LCAgentSlashSuggestion] = []
    @State private var mentionSuggestions: [LCAgentContextMention] = []
    @State private var dismissedPaletteInput: String?
    @State private var showPhotosPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var isCapturingScreenshot = false
    @State private var composerNotice: String?

    @State private var showModelSwitcherSheet = false
    @State private var showSessionsSheet = false
    @State private var showCheckpointsSheet = false
    @State private var showReviewSheet = false
    @State private var showSettingsSheet = false
    @State private var showDumpPickerSheet = false
    @State private var showSessionChangesSheet = false
    @State private var selectedDiffFilePath: String?
    @State private var showContextPopover = false
    @State private var skillsMemorySheetTab: LCAgentSkillsAndMemoryTab?
    @State private var previewImageItem: LCAgentImagePreviewItem?
    @State private var editingMessageDraft: LCAgentEditMessageDraft?
    @State private var textSelectionDraft: LCAgentTextSelectionDraft?
    @State private var isTransitioningToFloating = false
    @FocusState private var isComposerFocused: Bool

    private var activeProjectRoot: URL? {
        guard let projectId = manager.activeProjectId, !projectId.isEmpty else { return nil }
        return LCStudioProjectStore.projectDirectory(id: projectId)
    }

    private var activeProviderModels: [LCAgentModelOption] {
        let matching = manager.availableModels.filter { $0.provider == manager.config.activeProvider }
        return matching.isEmpty ? manager.config.activeProvider.fallbackModels : matching
    }

    var body: some View {
        let thread = LCAgentDisplayHelpers.unwrapThread(manager.currentThread)
        let sessionTitle = LCAgentDisplayHelpers.nonEmpty(thread?.title) ?? "New Session"
        let activeProject = manager.projects.first { $0.id == manager.activeProjectId }
        let needsConfiguration = !manager.hasConfiguredCredentials
        let activeModelName = manager.activeModelOption?.displayName ?? manager.config.selectedModelID
        let supportsVision = manager.activeModelOption?.supportsVision ?? true

        let transcriptView = LCAgentTranscriptScrollView(
            threadID: thread?.id ?? manager.currentThread.id,
            hasCompletedInitialLoad: manager.hasCompletedInitialLoad,
            messages: thread?.messages ?? [],
            isRunning: manager.isRunning,
            isIncognito: manager.isIncognito,
            pendingQuestions: manager.pendingQuestions,
            wasInterrupted: thread?.wasInterrupted ?? false,
            lastError: thread?.lastError,
            lastErrorKind: manager.lastErrorKind,
            needsConfiguration: needsConfiguration,
            activeProject: activeProject,
            activeDebugAppName: sharedModel.activeDebugApp?.displayName,
            latestDumpName: dumpStore.entries.first?.displayName,
            availableModelsForRegenerate: activeProviderModels,
            turnVariantInfo: { userMessageID in
                manager.turnVariantInfo(forUserMessageID: userMessageID)
            },
            turnFileChanges: { userMessageID in
                manager.fileChanges(forTurnUserMessageID: userMessageID)
            },
            onExitIncognito: {
                manager.exitIncognitoMode(restorePrevious: true)
            },
            onSelectStarterPrompt: { prompt in
                composerText = prompt
                isComposerFocused = true
            },
            onOpenSettings: { showSettingsSheet = true },
            onOpenModelSwitcher: { showModelSwitcherSheet = true },
            onNewSession: {
                manager.createNewSession(projectId: manager.activeProjectId)
            },
            onOpenDump: onOpenDump,
            onPreviewImage: { image, caption in
                previewImageItem = LCAgentImagePreviewItem(image: image, caption: caption)
            },
            onEditMessage: { messageID, existingText in
                editingMessageDraft = LCAgentEditMessageDraft(id: messageID, originalText: existingText)
            },
            onRegenerateTurn: { userMessageID, overrideModelID in
                manager.regenerateTurn(forUserMessageID: userMessageID, overrideModelID: overrideModelID)
            },
            onSelectTurnVariant: { userMessageID, index in
                manager.selectTurnVariant(forUserMessageID: userMessageID, index: index)
            },
            onForkSession: { messageID in
                manager.forkSession(upToMessageID: messageID)
            },
            onSelectMessageText: { text in
                textSelectionDraft = LCAgentTextSelectionDraft(text: text)
            },
            onOpenSessionChanges: {
                selectedDiffFilePath = nil
                showSessionChangesSheet = true
            },
            onOpenFileDiff: { change in
                selectedDiffFilePath = change.filePath
                showSessionChangesSheet = true
            },
            onDeleteTurn: { messageID in
                manager.deleteTurn(startingAt: messageID)
            },
            onSubmitQuestionAnswers: { answers in
                manager.submitQuestionAnswers(answers)
            },
            onCancelQuestion: {
                manager.cancelRun()
            },
            onResumeInterrupted: {
                manager.resumeInterruptedRun()
            },
            onRetryLastTurn: {
                manager.retryLastFailedTurn()
            },
            onDismissError: {
                manager.dismissLastError()
            }
        ) {
            let showSlashPalette = !slashSuggestions.isEmpty && dismissedPaletteInput != composerText
            let showMentionPalette = !showSlashPalette && !mentionSuggestions.isEmpty && dismissedPaletteInput != composerText

            VStack(spacing: 6) {
                if showSlashPalette {
                    LCAgentSlashPaletteView(
                        suggestions: slashSuggestions,
                        onSelect: { suggestion in
                            handleSlashSuggestionSelection(suggestion)
                        },
                        onDismiss: {
                            dismissedPaletteInput = composerText
                        }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if showMentionPalette {
                    LCAgentMentionPaletteView(
                        suggestions: mentionSuggestions,
                        attachedIDs: Set(attachedMentions.map(\.id)),
                        onSelect: { mention in
                            handleMentionSelection(mention)
                        },
                        onDismiss: {
                            dismissedPaletteInput = composerText
                        }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                LCAgentMentionChipsStrip(
                    activeSkill: activeInvokedSkill,
                    mentions: attachedMentions,
                    onRemoveSkill: {
                        activeInvokedSkill = nil
                    },
                    onRemoveMention: { mentionID in
                        attachedMentions.removeAll { $0.id == mentionID }
                    }
                )

                LCAgentComposerBar(
                    text: $composerText,
                    isFocused: $isComposerFocused,
                    showContextPopover: $showContextPopover,
                    providerName: manager.config.activeProvider.displayName,
                    modelDisplayName: activeModelName,
                    reasoningEffort: manager.config.enableThinking ? manager.config.reasoningEffort : .off,
                    activeContextTokens: manager.activeContextTokens,
                    isActiveContextEstimated: manager.isActiveContextEstimated,
                    lastTurnCacheReadTokens: manager.lastTurnCacheReadTokens,
                    lastTurnCacheHitPercent: manager.lastTurnCacheHitPercent,
                    inputTokens: thread?.totalInputTokens ?? 0,
                    outputTokens: thread?.totalOutputTokens ?? 0,
                    cacheReadTokens: manager.currentThreadCacheReadTokens,
                    cacheWriteTokens: manager.currentThreadCacheWriteTokens,
                    reasoningTokens: manager.currentThreadReasoningTokens,
                    estimatedCostUSD: manager.currentThreadCostUSD,
                    contextWindow: manager.activeContextWindow,
                    needsConfiguration: needsConfiguration,
                    attachments: attachments,
                    imageAttachments: imageAttachments,
                    hasExtraSendableContext: activeInvokedSkill != nil,
                    queuedSteers: manager.queuedSteers,
                    isRunning: manager.isRunning,
                    isCapturingScreenshot: isCapturingScreenshot,
                    isRecordingVoice: voiceController.activeOwnerID == Self.chatVoiceOwnerID && voiceController.isActive,
                    isStartingVoice: voiceController.activeOwnerID == Self.chatVoiceOwnerID && voiceController.isStarting,
                    voiceBands: voiceController.activeOwnerID == Self.chatVoiceOwnerID ? voiceController.frequencyBands : [],
                    voiceDominantHz: voiceController.activeOwnerID == Self.chatVoiceOwnerID ? voiceController.dominantFrequencyHz : 0,
                    supportsVision: supportsVision,
                    composerNotice: voiceController.errorMessage ?? composerNotice,
                    hasActiveDebugApp: (DataManager.shared.model.activeDebugManager ?? sharedModel.activeDebugManager) != nil,
                    activeDebugAppName: sharedModel.activeDebugApp?.displayName,
                    activeProject: activeProject,
                    uniqueEditedFileCount: manager.uniqueEditedFileCount,
                    onOpenModelSwitcher: { showModelSwitcherSheet = true },
                    onOpenSessionChanges: {
                        selectedDiffFilePath = nil
                        showSessionChangesSheet = true
                    },
                    onSelectReasoningEffort: { effort in
                        var updated = manager.config
                        updated.reasoningEffort = effort
                        updated.enableThinking = !effort.isDisabled
                        manager.saveConfig(updated, refreshCatalogIfChanged: false)
                    },
                    onNewSession: {
                        manager.createNewSession(projectId: manager.activeProjectId)
                    },
                    onOpenSkillsAndMemory: {
                        skillsMemorySheetTab = .skills
                    },
                    onCaptureDebugScreenshot: {
                        Task { await captureDebugAppScreenshot() }
                    },
                    onPickPhotos: {
                        if imageAttachments.count >= Self.maxImageAttachments {
                            composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
                        } else {
                            showPhotosPicker = true
                        }
                    },
                    onPasteClipboardImage: {
                        Task { await pasteClipboardImage() }
                    },
                    onToggleDebugContext: toggleDebugAppAttachment,
                    onPickDump: { showDumpPickerSheet = true },
                    onToggleProjectContext: toggleActiveProjectAttachment,
                    onRemoveAttachment: removeAttachment,
                    onRemoveImageAttachment: removeImageAttachment,
                    onPreviewImage: { image, caption in
                        previewImageItem = LCAgentImagePreviewItem(image: image, caption: caption)
                    },
                    onRemoveQueuedSteer: { steerID in
                        manager.removeQueuedSteer(id: steerID)
                    },
                    onDismissNotice: {
                        voiceController.clearError()
                        composerNotice = nil
                    },
                    onToggleVoiceInput: toggleVoiceInput,
                    onSend: sendOrSteerPrompt,
                    onCancel: {
                        manager.cancelRun()
                    }
                )
            }
            .animation(.snappy(duration: 0.2), value: showSlashPalette)
            .animation(.snappy(duration: 0.2), value: showMentionPalette)
        }

        applyFullSheetToolbar(
            to: transcriptView,
            sessionTitle: sessionTitle,
            activeProjectName: activeProject?.name
        )
        .environment(\.lcAgentOpenFileInBuilder, onOpenFileInIDE)
        .photosPicker(
            isPresented: $showPhotosPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: max(1, Self.maxImageAttachments - imageAttachments.count),
            matching: .images
        )
        .onChange(of: selectedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            let itemsToLoad = newItems
            selectedPhotoItems = []
            Task { await loadPickedPhotos(itemsToLoad) }
        }
        .task(id: composerNotice) {
            guard composerNotice != nil else { return }
            try? await Task.sleep(for: .seconds(4.5))
            guard !Task.isCancelled else { return }
            composerNotice = nil
        }
        .onChange(of: composerText) { _, newValue in
            if newValue != dismissedPaletteInput {
                dismissedPaletteInput = nil
            }
            refreshSlashAndMentionSuggestions()
        }
        .onChange(of: manager.activeProjectId) { _, _ in
            refreshSlashAndMentionSuggestions()
        }
        .onChange(of: skillsMemorySheetTab) { _, newTab in
            if newTab == nil {
                refreshSlashAndMentionSuggestions()
            }
        }
        .task(id: voiceController.errorMessage) {
            guard voiceController.errorMessage != nil else { return }
            try? await Task.sleep(for: .seconds(4.0))
            guard !Task.isCancelled else { return }
            voiceController.clearError()
        }
        .sheet(isPresented: $showModelSwitcherSheet) {
            LCAgentQuickModelSwitcherSheet(
                onOpenFullSettings: {
                    showModelSwitcherSheet = false
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(250))
                        showSettingsSheet = true
                    }
                }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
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
        .sheet(isPresented: $showSessionChangesSheet, onDismiss: {
            selectedDiffFilePath = nil
        }) {
            LCAgentSessionChangesSheet(
                initialSelectedFilePath: selectedDiffFilePath,
                onOpenFileInIDE: onOpenFileInIDE
            )
        }
        .sheet(item: $textSelectionDraft) { draft in
            LCAgentMessageTextSelectionSheet(text: draft.text)
        }
        .sheet(item: $skillsMemorySheetTab) { tab in
            LCAgentSkillsAndMemorySheet(
                initialTab: tab,
                projectRoot: activeProjectRoot,
                activeProjectId: manager.activeProjectId,
                isIncognito: manager.isIncognito,
                onInvokeSkill: { skill in
                    activeInvokedSkill = skill
                    isComposerFocused = true
                }
            )
        }
        .sheet(item: $previewImageItem) { item in
            LCAgentImagePreviewSheet(item: item)
        }
        .sheet(item: $editingMessageDraft) { draft in
            LCAgentEditMessageSheet(initialText: draft.originalText) { updatedText in
                manager.editAndResend(messageID: draft.id, newText: updatedText)
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .task {
            await manager.waitUntilLoaded()
            consumeInitialPromptIfNeeded()
        }
        .onAppear {
            isTransitioningToFloating = false
            manager.ensureLoaded()
            consumeInitialPromptIfNeeded()
            consumePendingOverlayDraftIfNeeded()
        }
        .onDisappear {
            voiceController.cancel(ownerID: Self.chatVoiceOwnerID)
            if presentationMode == .fullSheet {
                let movingToFloating = isTransitioningToFloating || overlayManager.isPresented
                isTransitioningToFloating = false
                if !movingToFloating && manager.isIncognito {
                    Task { @MainActor in
                        await Task.yield()
                        let stillInStudio = DataManager.shared.model.isStudioPresented
                        let inFloating = LCAgentOverlayManager.shared.isPresented
                        if !stillInStudio && !inFloating && LCAgentSessionManager.shared.isIncognito {
                            LCAgentSessionManager.shared.exitIncognitoMode(restorePrevious: true)
                        }
                    }
                }
            }
        }
        .onChange(of: sharedModel.studioInitialPrompt) { _, _ in
            consumeInitialPromptIfNeeded()
        }
        .onChange(of: overlayManager.pendingComposerDraft) { _, _ in
            consumePendingOverlayDraftIfNeeded()
        }
    }

    @ViewBuilder
    private func applyFullSheetToolbar<Content: View>(
        to content: Content,
        sessionTitle: String,
        activeProjectName: String?
    ) -> some View {
        if presentationMode == .fullSheet {
            let trimmedProjectName = LCAgentDisplayHelpers.nonEmpty(activeProjectName)
            let sessionSectionTitle: String = {
                let title = manager.isIncognito ? "Incognito Chat" : sessionTitle
                if let trimmedProjectName {
                    return "\(title) · \(trimmedProjectName)"
                }
                return title
            }()
            let reviewFindingsCount = manager.reviewFindings.count
            let indicatorColor: Color? = reviewFindingsCount > 0
                ? .orange
                : (manager.isIncognito ? .indigo : nil)

            content.toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if manager.uniqueEditedFileCount > 0 {
                        Button {
                            selectedDiffFilePath = nil
                            showSessionChangesSheet = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "doc.badge.gearshape")
                                    .font(.caption.weight(.semibold))
                                Text("Changes (\(manager.uniqueEditedFileCount))")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                            }
                        }
                        .accessibilityLabel("Session changes, \(manager.uniqueEditedFileCount) edited files")
                    }

                    Button {
                        manager.createNewSession(projectId: manager.activeProjectId)
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                    .accessibilityLabel("New Chat")

                    Menu {
                        Section(sessionSectionTitle) {
                            Button("Session History", systemImage: "clock") {
                                showSessionsSheet = true
                            }

                            Toggle(
                                "Incognito Mode",
                                systemImage: "eye.slash",
                                isOn: Binding(
                                    get: { manager.isIncognito },
                                    set: { _ in manager.toggleIncognitoMode() }
                                )
                            )
                        }

                        Section {
                            Button("Float Overlay", systemImage: "pip.enter") {
                                isTransitioningToFloating = true
                                DataManager.shared.model.isStudioPresented = false
                                LCAgentOverlayManager.shared.enterUniversalFloatingMode(startExpanded: false)
                            }

                            Button("Open Builder", systemImage: "hammer") {
                                sharedModel.openBuilder(
                                    tab: sharedModel.activeBuilderTab,
                                    projectId: manager.activeProjectId
                                )
                            }
                        }

                        Section {
                            Button("Skills & Memory", systemImage: "wand.and.stars") {
                                skillsMemorySheetTab = .skills
                            }

                            Button("Workspace Checkpoints", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90") {
                                showCheckpointsSheet = true
                            }

                            Button(
                                reviewFindingsCount > 0
                                    ? "Fresh-Eyes Review (\(reviewFindingsCount))"
                                    : "Fresh-Eyes Review",
                                systemImage: "checkmark.shield"
                            ) {
                                showReviewSheet = true
                            }

                            Button("Compact Context", systemImage: "arrow.down.right.and.arrow.up.left") {
                                Task { await runCompactCommand() }
                            }
                        }

                        Section {
                            Button("Agent Settings", systemImage: "gearshape") {
                                showSettingsSheet = true
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .overlay(alignment: .topTrailing) {
                                if let indicatorColor {
                                    Circle()
                                        .fill(indicatorColor)
                                        .frame(width: 7, height: 7)
                                        .offset(x: 4, y: -4)
                                        .accessibilityHidden(true)
                                }
                            }
                    }
                    .accessibilityLabel(
                        reviewFindingsCount > 0
                            ? "More Agent Actions, \(reviewFindingsCount) review findings"
                            : (manager.isIncognito ? "More Agent Actions, Incognito Mode active" : "More Agent Actions")
                    )
                }
            }
        } else {
            content
        }
    }

    // MARK: - Composer & Multimodal Actions

    private func toggleVoiceInput() {
        if !(voiceController.activeOwnerID == Self.chatVoiceOwnerID && voiceController.isActive) {
            voiceBaseDraft = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        voiceController.clearError()
        voiceController.toggle(ownerID: Self.chatVoiceOwnerID) { spoken in
            let cleaned = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { return }
            composerText = voiceBaseDraft.isEmpty ? cleaned : "\(voiceBaseDraft) \(cleaned)"
        }
    }

    // MARK: - Slash Command & Mention Engine Helpers

    private func refreshSlashAndMentionSuggestions() {
        let input = composerText
        let trimmedLeading = input.drop(while: { $0 == " " || $0 == "\t" })
        if trimmedLeading.hasPrefix("/") && !input.contains("\n") && !input.contains("\r") {
            let detectedSlash = LCAgentSlashMentionEngine.detectSlashSuggestions(
                input: input,
                projectRoot: activeProjectRoot
            )
            slashSuggestions = detectedSlash
            if !detectedSlash.isEmpty {
                mentionSuggestions = []
                return
            }
        } else {
            slashSuggestions = []
        }

        if input.contains("@") {
            let activeProject = manager.projects.first { $0.id == manager.activeProjectId }
            if let match = LCAgentSlashMentionEngine.detectMentionSuggestions(
                input: input,
                activeProject: activeProject,
                dumps: dumpStore.entries
            ), !match.suggestions.isEmpty {
                mentionSuggestions = match.suggestions
            } else {
                mentionSuggestions = []
            }
        } else {
            mentionSuggestions = []
        }
    }

    private func handleMentionSelection(_ mention: LCAgentContextMention) {
        let activeProject = manager.projects.first { $0.id == manager.activeProjectId }
        if let match = LCAgentSlashMentionEngine.detectMentionSuggestions(
            input: composerText,
            activeProject: activeProject,
            dumps: dumpStore.entries
        ) {
            var updated = composerText
            updated.replaceSubrange(match.tokenRange, with: "")
            while updated.hasSuffix("  ") {
                updated.removeLast()
            }
            composerText = updated
        }

        if !attachedMentions.contains(where: { $0.id == mention.id }) {
            attachedMentions.append(mention)
        }
        mentionSuggestions = []
        dismissedPaletteInput = nil
        isComposerFocused = true
    }

    private func handleSlashSuggestionSelection(_ suggestion: LCAgentSlashSuggestion) {
        slashSuggestions = []
        mentionSuggestions = []
        dismissedPaletteInput = nil

        switch suggestion.kind {
        case .skill(let skill):
            activeInvokedSkill = skill
            composerText = ""
            isComposerFocused = true
        case .builtin(.search):
            composerText = "/search "
            isComposerFocused = true
        case .builtin(let command):
            composerText = ""
            executeBuiltinSlashCommand(command, arguments: "")
        }
    }

    private func executeBuiltinSlashCommand(
        _ command: LCAgentBuiltinSlashCommand,
        arguments: String
    ) {
        let trimmedArg = arguments.trimmingCharacters(in: .whitespacesAndNewlines)

        switch command {
        case .compact:
            Task { await runCompactCommand() }

        case .newChat:
            manager.createNewSession(projectId: manager.activeProjectId)
            attachments.removeAll()
            imageAttachments.removeAll()
            attachedMentions.removeAll()
            activeInvokedSkill = nil
            composerNotice = manager.isIncognito
                ? "Started a fresh incognito chat."
                : "Started a new chat session."

        case .incognito:
            manager.toggleIncognitoMode()
            composerNotice = manager.isIncognito
                ? "Incognito Mode enabled — chat disappears on exit."
                : "Exited Incognito Mode."

        case .memory:
            skillsMemorySheetTab = .memory

        case .skills:
            skillsMemorySheetTab = .skills

        case .model:
            showModelSwitcherSheet = true

        case .sessions:
            showSessionsSheet = true

        case .context:
            showContextPopover = true

        case .mcp:
            Task { await runMCPCommand() }

        case .effort:
            if trimmedArg.isEmpty {
                let cycleOrder: [LCAgentReasoningEffort] = [.auto, .low, .medium, .high, .xhigh, .max, .off]
                let current = manager.config.enableThinking ? manager.config.reasoningEffort : .off
                let nextIndex = ((cycleOrder.firstIndex(of: current) ?? 0) + 1) % cycleOrder.count
                let nextEffort = cycleOrder[nextIndex]
                var updated = manager.config
                updated.reasoningEffort = nextEffort
                updated.enableThinking = !nextEffort.isDisabled
                manager.saveConfig(updated, refreshCatalogIfChanged: false)
                composerNotice = "Reasoning effort set to \(nextEffort.displayName)."
            } else if let parsed = parseReasoningEffortArgument(trimmedArg) {
                var updated = manager.config
                updated.reasoningEffort = parsed
                updated.enableThinking = !parsed.isDisabled
                manager.saveConfig(updated, refreshCatalogIfChanged: false)
                composerNotice = "Reasoning effort set to \(parsed.displayName)."
            } else {
                composerNotice = "Unknown effort '\(trimmedArg)'. Use: auto, off, minimal, low, medium, high, xhigh, or max."
            }

        case .search:
            guard !trimmedArg.isEmpty else {
                composerText = "/search "
                isComposerFocused = true
                composerNotice = "Enter a query after /search (e.g. /search Swift 6 concurrency)."
                return
            }
            let payloads = attachments.map(\.contextPayload)
            let pendingImages = imageAttachments
            let pendingMentions = attachedMentions
            let pendingSkillName = activeInvokedSkill?.name
            attachments.removeAll()
            imageAttachments.removeAll()
            attachedMentions.removeAll()
            activeInvokedSkill = nil
            isComposerFocused = false
            manager.sendUserMessage(
                "Use live web_search to research and answer with current sources: \(trimmedArg)",
                contextAttachments: payloads,
                imageAttachments: pendingImages,
                attachedMentions: pendingMentions,
                invokedSkillName: pendingSkillName
            )

        case .help:
            composerNotice = "Commands: /compact, /new, /incognito, /skills, /memory, /model, /effort, /search, /context, /mcp, /sessions • Type @ to attach project files, apps, dumps, @memory, or @linux."
        }
    }

    private func parseReasoningEffortArgument(_ raw: String) -> LCAgentReasoningEffort? {
        switch raw.lowercased() {
        case "auto": return .auto
        case "off", "none", "disabled", "false", "0": return .off
        case "minimal", "min": return .minimal
        case "low": return .low
        case "medium", "med": return .medium
        case "high": return .high
        case "xhigh", "x-high", "x_high", "extra_high", "extrahigh": return .xhigh
        case "max": return .max
        default: return nil
        }
    }

    private func runCompactCommand() async {
        composerNotice = "Compacting conversation context…"
        let summary = await manager.compactCurrentSessionNow()
        composerNotice = summary
    }

    private func runMCPCommand() async {
        let mcpManager = LCMCPClientManager.shared
        let enabledServers = mcpManager.servers.filter(\.isEnabled)
        guard !enabledServers.isEmpty else {
            composerNotice = "No enabled MCP servers configured. Opening Settings…"
            showSettingsSheet = true
            return
        }
        composerNotice = "Reconnecting \(enabledServers.count) enabled MCP server\(enabledServers.count == 1 ? "" : "s")…"
        await mcpManager.refreshAllEnabled(forceReconnect: true)
        let toolCount = enabledServers.reduce(0) { partial, server in
            partial + (mcpManager.discoveredToolsByServer[server.id]?.count ?? 0)
        }
        composerNotice = "MCP refreshed: \(enabledServers.count) server\(enabledServers.count == 1 ? "" : "s") synced (\(toolCount) tool\(toolCount == 1 ? "" : "s"))."
    }

    private func sendOrSteerPrompt() {
        voiceController.cancel(ownerID: Self.chatVoiceOwnerID)
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !imageAttachments.isEmpty || activeInvokedSkill != nil else { return }

        if let parsedSlash = LCAgentSlashMentionEngine.parseSubmittedSlashCommand(
            trimmed,
            projectRoot: activeProjectRoot
        ) {
            switch parsedSlash.command {
            case .builtin(let command):
                composerText = ""
                voiceBaseDraft = ""
                slashSuggestions = []
                mentionSuggestions = []
                dismissedPaletteInput = nil
                executeBuiltinSlashCommand(command, arguments: parsedSlash.arguments)
                return

            case .skill(let skill):
                let payloads = attachments.map(\.contextPayload)
                let pendingImages = imageAttachments
                let pendingMentions = attachedMentions
                composerText = ""
                voiceBaseDraft = ""
                attachments.removeAll()
                imageAttachments.removeAll()
                attachedMentions.removeAll()
                activeInvokedSkill = nil
                slashSuggestions = []
                mentionSuggestions = []
                dismissedPaletteInput = nil
                isComposerFocused = false

                let promptText = parsedSlash.arguments.isEmpty ? "Run /\(skill.name)" : parsedSlash.arguments
                manager.sendUserMessage(
                    promptText,
                    contextAttachments: payloads,
                    imageAttachments: pendingImages,
                    attachedMentions: pendingMentions,
                    invokedSkillName: skill.name
                )
                return
            }
        }

        let payloads = attachments.map(\.contextPayload)
        let pendingImages = imageAttachments
        let pendingMentions = attachedMentions
        let pendingSkillName = activeInvokedSkill?.name
        composerText = ""
        voiceBaseDraft = ""
        attachments.removeAll()
        imageAttachments.removeAll()
        attachedMentions.removeAll()
        activeInvokedSkill = nil
        slashSuggestions = []
        mentionSuggestions = []
        dismissedPaletteInput = nil
        isComposerFocused = false

        let effectivePrompt: String
        if !trimmed.isEmpty {
            effectivePrompt = trimmed
        } else if let pendingSkillName {
            effectivePrompt = "Run /\(pendingSkillName)"
        } else {
            effectivePrompt = ""
        }

        manager.sendUserMessage(
            effectivePrompt,
            contextAttachments: payloads,
            imageAttachments: pendingImages,
            attachedMentions: pendingMentions,
            invokedSkillName: pendingSkillName
        )
    }

    private func captureDebugAppScreenshot() async {
        guard imageAttachments.count < Self.maxImageAttachments else {
            composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
            return
        }
        guard let debugManager = DataManager.shared.model.activeDebugManager ?? sharedModel.activeDebugManager else {
            composerNotice = "No active Debug Studio app is running. Launch an app in Debug Mode to capture a screenshot."
            return
        }

        isCapturingScreenshot = true
        defer { isCapturingScreenshot = false }

        do {
            let result = try await debugManager.captureScreenshot(includeTree: false, maxWidth: 1080)
            guard !result.pngBase64.isEmpty,
                  let rawData = Data(base64Encoded: result.pngBase64, options: .ignoreUnknownCharacters) else {
                composerNotice = "Debug app returned an empty screenshot."
                return
            }
            guard let jpegBase64 = await LCAgentImageProcessor.encodeDownscaledJPEG(
                from: rawData,
                maxDimension: 1280,
                quality: 0.78
            ) else {
                composerNotice = "Could not compress captured debug screenshot."
                return
            }
            guard imageAttachments.count < Self.maxImageAttachments else {
                composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
                return
            }
            let appLabel = sharedModel.activeDebugApp?.displayName ?? "Debug App"
            imageAttachments.append(
                LCAgentImageAttachment(
                    dataBase64: jpegBase64,
                    mimeType: "image/jpeg",
                    caption: "\(appLabel) (\(result.width)×\(result.height))"
                )
            )
        } catch {
            composerNotice = "Screenshot failed: \(error.localizedDescription)"
        }
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        var failedCount = 0
        var lastErrorDescription: String?
        var skippedForLimit = false

        for item in items {
            if imageAttachments.count >= Self.maxImageAttachments {
                skippedForLimit = true
                break
            }
            do {
                guard let rawData = try await item.loadTransferable(type: Data.self),
                      let base64 = await LCAgentImageProcessor.encodeDownscaledJPEG(from: rawData) else {
                    failedCount += 1
                    continue
                }
                if imageAttachments.count >= Self.maxImageAttachments {
                    skippedForLimit = true
                    break
                }
                imageAttachments.append(
                    LCAgentImageAttachment(
                        dataBase64: base64,
                        mimeType: "image/jpeg",
                        caption: nil
                    )
                )
            } catch {
                failedCount += 1
                lastErrorDescription = error.localizedDescription
            }
        }

        if failedCount > 0 {
            if failedCount == 1, let lastErrorDescription {
                composerNotice = "Could not load selected photo: \(lastErrorDescription)"
            } else if failedCount == 1 {
                composerNotice = "Could not load or decode the selected photo."
            } else {
                composerNotice = "Could not load \(failedCount) selected photos."
            }
        } else if skippedForLimit {
            composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
        }
    }

    private func pasteClipboardImage() async {
        guard imageAttachments.count < Self.maxImageAttachments else {
            composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
            return
        }
        guard let image = UIPasteboard.general.image else {
            composerNotice = "No image found on the clipboard."
            return
        }
        if let base64 = await LCAgentImageProcessor.encodeDownscaledJPEG(from: image) {
            guard imageAttachments.count < Self.maxImageAttachments else {
                composerNotice = "You can attach up to \(Self.maxImageAttachments) images per message."
                return
            }
            imageAttachments.append(
                LCAgentImageAttachment(
                    dataBase64: base64,
                    mimeType: "image/jpeg",
                    caption: "Pasted Image"
                )
            )
        } else {
            composerNotice = "Could not encode pasted clipboard image."
        }
    }

    private func toggleDebugAppAttachment() {
        let id = "context.debug.active"
        if let existingIndex = attachments.firstIndex(where: { $0.id == id }) {
            attachments.remove(at: existingIndex)
            return
        }
        guard let debugManager = DataManager.shared.model.activeDebugManager ?? sharedModel.activeDebugManager else { return }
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

    private func removeImageAttachment(_ id: UUID) {
        imageAttachments.removeAll { $0.id == id }
    }

    private func consumeInitialPromptIfNeeded() {
        guard let prompt = sharedModel.studioInitialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty else {
            return
        }
        sharedModel.studioInitialPrompt = nil

        if manager.hasConfiguredCredentials && !manager.isRunning {
            manager.sendPrompt(prompt, contextAttachments: [], imageAttachments: [])
        } else {
            composerText = prompt
            isComposerFocused = true
        }
    }

    private func consumePendingOverlayDraftIfNeeded() {
        guard let draft = overlayManager.pendingComposerDraft?.trimmingCharacters(in: .whitespacesAndNewlines),
              !draft.isEmpty else {
            return
        }
        overlayManager.pendingComposerDraft = nil
        let existing = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        composerText = existing.isEmpty ? draft : "\(existing) \(draft)"
    }
}

// MARK: - Off-Main Image Downscaler & JPEG Encoder

private enum LCAgentImageProcessor {
    static func encodeDownscaledJPEG(
        from rawData: Data,
        maxDimension: CGFloat = 1280,
        quality: CGFloat = 0.8
    ) async -> String? {
        await Task.detached(priority: .userInitiated) {
            downscaleAndEncode(data: rawData, maxDimension: maxDimension, quality: quality)
        }.value
    }

    static func encodeDownscaledJPEG(
        from image: UIImage,
        maxDimension: CGFloat = 1280,
        quality: CGFloat = 0.8
    ) async -> String? {
        await Task.detached(priority: .userInitiated) {
            downscaleAndEncode(image, maxDimension: maxDimension, quality: quality)
        }.value
    }

    private nonisolated static func downscaleAndEncode(
        data rawData: Data,
        maxDimension: CGFloat,
        quality: CGFloat
    ) -> String? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(rawData as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let maxPixels = max(1, Int(maxDimension.rounded()))
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }
        let thumbnailImage = UIImage(cgImage: cgImage)
        guard let jpegData = thumbnailImage.jpegData(compressionQuality: quality) else {
            return nil
        }
        return jpegData.base64EncodedString()
    }

    private nonisolated static func downscaleAndEncode(
        _ image: UIImage,
        maxDimension: CGFloat,
        quality: CGFloat
    ) -> String? {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let longest = max(size.width, size.height)
        let targetImage: UIImage
        if longest > maxDimension {
            let scale = maxDimension / longest
            let targetSize = CGSize(
                width: max(1, (size.width * scale).rounded()),
                height: max(1, (size.height * scale).rounded())
            )
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
            targetImage = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        } else {
            targetImage = image
        }
        guard let jpegData = targetImage.jpegData(compressionQuality: quality) else {
            return nil
        }
        return jpegData.base64EncodedString()
    }
}

// MARK: - Context Usage Popover

private struct LCAgentContextUsagePopover: View {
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

// MARK: - Quick In-Chat Model & Provider Switcher Sheet

private struct LCAgentQuickModelSwitcherSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let manager = LCAgentSessionManager.shared

    let onOpenFullSettings: () -> Void

    private struct ProviderCatalogState: Equatable {
        let models: [LCAgentModelOption]
        let isFallback: Bool
        let errorMessage: String?
        let fetchedAt: Date?
        let isLoading: Bool
    }

    private struct FetchTrigger: Equatable {
        let provider: LCAgentProviderKind
        let refreshNonce: Int
    }

    @State private var selectedProvider: LCAgentProviderKind = LCAgentSessionManager.shared.config.activeProvider
    @State private var searchText = ""
    @State private var modalityFilter: LCAgentModelModalityFilter = .all
    @State private var catalogByProvider: [LCAgentProviderKind: ProviderCatalogState] = [:]
    @State private var refreshNonce = 0
    @State private var forceRefreshPending = false

    private func previewConfig(for provider: LCAgentProviderKind) -> LCAgentProviderConfig {
        var cfg = manager.config
        cfg.activeProvider = provider
        return cfg
    }

    private var activeCatalogState: ProviderCatalogState {
        if let local = catalogByProvider[selectedProvider] {
            return local
        }
        if selectedProvider == manager.config.activeProvider {
            let matching = manager.availableModels.filter { $0.provider == selectedProvider }
            if !matching.isEmpty && !manager.isUsingFallbackModels {
                return ProviderCatalogState(
                    models: matching,
                    isFallback: false,
                    errorMessage: manager.modelFetchError,
                    fetchedAt: manager.lastModelsFetchedAt,
                    isLoading: manager.isLoadingModels
                )
            }
            return ProviderCatalogState(
                models: matching.isEmpty ? selectedProvider.fallbackModels : matching,
                isFallback: true,
                errorMessage: manager.modelFetchError,
                fetchedAt: nil,
                isLoading: manager.isLoadingModels
            )
        }
        return ProviderCatalogState(
            models: selectedProvider.fallbackModels,
            isFallback: true,
            errorMessage: nil,
            fetchedAt: nil,
            isLoading: true
        )
    }

    private var providerModels: [LCAgentModelOption] {
        let models = activeCatalogState.models
        return models.isEmpty ? selectedProvider.fallbackModels : models
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredModels: [LCAgentModelOption] {
        providerModels.filter { model in
            guard modalityFilter.matches(model) else { return false }
            guard !trimmedSearch.isEmpty else { return true }
            return model.displayName.localizedCaseInsensitiveContains(trimmedSearch)
                || model.id.localizedCaseInsensitiveContains(trimmedSearch)
        }
    }

    private var hasExactModelMatch: Bool {
        guard !trimmedSearch.isEmpty else { return true }
        return providerModels.contains { $0.id.caseInsensitiveCompare(trimmedSearch) == .orderedSame }
    }

    private var currentSelectedModelID: String {
        if selectedProvider == manager.config.activeProvider {
            return manager.config.selectedModelID
        }
        return previewConfig(for: selectedProvider).selectedModelID
    }

    var body: some View {
        let state = activeCatalogState

        NavigationStack {
            VStack(spacing: 0) {
                // Horizontal provider chips with cached credential status dots
                ScrollViewReader { providerProxy in
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(LCAgentProviderKind.allCases) { provider in
                                let isChosen = provider == selectedProvider
                                let hasCreds = manager.hasCredentials(for: provider)

                                Button {
                                    selectedProvider = provider
                                } label: {
                                    HStack(spacing: 6) {
                                        Circle()
                                            .fill(hasCreds ? Color.green : Color.orange)
                                            .frame(width: 7, height: 7)
                                            .accessibilityHidden(true)
                                        Image(systemName: provider.systemImage)
                                            .font(.caption.weight(.semibold))
                                            .accessibilityHidden(true)
                                        Text(provider.displayName)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(isChosen ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 44)
                                    .background {
                                        Capsule()
                                            .fill(isChosen ? Color.accentColor.opacity(0.16) : Color(uiColor: .secondarySystemGroupedBackground))
                                    }
                                    .overlay {
                                        Capsule()
                                            .strokeBorder(
                                                isChosen ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08),
                                                lineWidth: 0.9
                                            )
                                    }
                                    .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .id(provider)
                                .accessibilityLabel("\(provider.displayName), \(hasCreds ? "configured" : "needs configuration")")
                                .accessibilityAddTraits(isChosen ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                    }
                    .scrollIndicators(.hidden)
                    .onAppear {
                        providerProxy.scrollTo(selectedProvider, anchor: .center)
                    }
                    .onChange(of: selectedProvider) { _, newProvider in
                        if reduceMotion {
                            providerProxy.scrollTo(newProvider, anchor: .center)
                        } else {
                            withAnimation(.snappy(duration: 0.22)) {
                                providerProxy.scrollTo(newProvider, anchor: .center)
                            }
                        }
                    }
                }

                Divider()

                LCAgentModelModalityFilterBar(
                    selectedFilter: $modalityFilter,
                    models: providerModels
                )

                List {
                    // Live / Fallback status header (strictly scoped to selectedProvider)
                    Section {
                        if state.isLoading {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Fetching models from \(selectedProvider.displayName)…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if state.isFallback {
                            ViewThatFits(in: .horizontal) {
                                HStack(alignment: .center, spacing: 10) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundStyle(.orange)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Showing Built-in Defaults")
                                            .font(.caption.weight(.semibold))
                                        Text(state.errorMessage ?? "Configure credentials or retry to load live models.")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 6)
                                    Button("Retry") {
                                        triggerForceRefresh()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }

                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(alignment: .top, spacing: 10) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .foregroundStyle(.orange)
                                            .accessibilityHidden(true)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("Showing Built-in Defaults")
                                                .font(.caption.weight(.semibold))
                                            Text(state.errorMessage ?? "Configure credentials or retry to load live models.")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                    Button("Retry") {
                                        triggerForceRefresh()
                                    }
                                    .buttonStyle(.bordered)
                                    .buttonSizing(.flexible)
                                }
                            }
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .accessibilityHidden(true)
                                Text("^[\(providerModels.count) live model](inflect: true)")
                                    .font(.caption.weight(.semibold))
                                Spacer()
                                if let fetchedAt = state.fetchedAt {
                                    Text(LCAgentDisplayHelpers.formatTimeOnly(fetchedAt))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    // Custom query option when no exact match
                    if !trimmedSearch.isEmpty && !hasExactModelMatch {
                        Section {
                            Button {
                                manager.selectProviderAndModel(provider: selectedProvider, modelID: trimmedSearch)
                                dismiss()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundStyle(.tint)
                                        .accessibilityHidden(true)
                                    Text("Use \"\(trimmedSearch)\" as custom model ID")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Spacer()
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Section {
                        if filteredModels.isEmpty && !state.isLoading {
                            if modalityFilter != .all && trimmedSearch.isEmpty {
                                ContentUnavailableView {
                                    Label("No \(modalityFilter.title) Models", systemImage: modalityFilter.systemImage ?? "sparkles")
                                } description: {
                                    Text("No models from \(selectedProvider.displayName) match the \(modalityFilter.title) filter.")
                                } actions: {
                                    Button("Show All Models") {
                                        modalityFilter = .all
                                    }
                                    .buttonStyle(.bordered)
                                }
                                .listRowBackground(Color.clear)
                            } else {
                                ContentUnavailableView.search(text: searchText)
                                    .listRowBackground(Color.clear)
                            }
                        } else {
                            ForEach(filteredModels) { model in
                                LCAgentModelPickerRow(
                                    model: model,
                                    isSelected: model.id == currentSelectedModelID && selectedProvider == manager.config.activeProvider,
                                    onSelect: {
                                        manager.selectProviderAndModel(provider: selectedProvider, modelID: model.id)
                                        dismiss()
                                    }
                                )
                            }
                        }
                    }

                    Section {
                        Button(action: onOpenFullSettings) {
                            HStack(spacing: 10) {
                                Image(systemName: "slider.horizontal.3")
                                    .foregroundStyle(.tint)
                                Text("Provider & Auth Settings…")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.insetGrouped)
            }
            .navigationTitle("Switch Model")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "Search or type custom model ID")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        triggerForceRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(state.isLoading)
                    .accessibilityLabel("Refresh Models")
                }
            }
            .task(id: FetchTrigger(provider: selectedProvider, refreshNonce: refreshNonce)) {
                let shouldForce = forceRefreshPending
                forceRefreshPending = false
                await loadCatalog(for: selectedProvider, force: shouldForce)
            }
        }
    }

    private func triggerForceRefresh() {
        forceRefreshPending = true
        refreshNonce &+= 1
    }

    private func loadCatalog(for provider: LCAgentProviderKind, force: Bool) async {
        // Reuse fresh local live catalog unless force-refreshed
        if !force,
           let existing = catalogByProvider[provider],
           !existing.isFallback,
           !existing.models.isEmpty,
           let fetchedAt = existing.fetchedAt,
           Date().timeIntervalSince(fetchedAt) < 300 {
            return
        }

        // Seed from manager's active catalog cache without clobbering manager state
        if !force,
           provider == manager.config.activeProvider,
           !manager.isUsingFallbackModels,
           let fetchedAt = manager.lastModelsFetchedAt,
           Date().timeIntervalSince(fetchedAt) < 300 {
            let matching = manager.availableModels.filter { $0.provider == provider }
            if !matching.isEmpty {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: matching,
                    isFallback: false,
                    errorMessage: nil,
                    fetchedAt: fetchedAt,
                    isLoading: false
                )
                return
            }
        }

        let prior = catalogByProvider[provider]
        let targetConfig = previewConfig(for: provider)
        catalogByProvider[provider] = ProviderCatalogState(
            models: prior?.models ?? provider.fallbackModels,
            isFallback: prior?.isFallback ?? true,
            errorMessage: nil,
            fetchedAt: prior?.fetchedAt,
            isLoading: true
        )

        do {
            let result = try await LCAgentLLMClient.fetchModelCatalog(config: targetConfig)
            guard !Task.isCancelled else { return }

            if !result.isFallback && !result.models.isEmpty {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: result.models,
                    isFallback: false,
                    errorMessage: nil,
                    fetchedAt: result.fetchedAt,
                    isLoading: false
                )
                // Persists to disk cache and only updates manager.availableModels when matching active provider
                manager.applyFetchedModels(result.models, for: targetConfig)
            } else {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: result.models.isEmpty ? provider.fallbackModels : result.models,
                    isFallback: true,
                    errorMessage: result.fetchError,
                    fetchedAt: nil,
                    isLoading: false
                )
            }
        } catch is CancellationError {
            if let current = catalogByProvider[provider], current.isLoading {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: current.models,
                    isFallback: current.isFallback,
                    errorMessage: current.errorMessage,
                    fetchedAt: current.fetchedAt,
                    isLoading: false
                )
            }
        } catch LCAgentError.cancelled {
            if let current = catalogByProvider[provider], current.isLoading {
                catalogByProvider[provider] = ProviderCatalogState(
                    models: current.models,
                    isFallback: current.isFallback,
                    errorMessage: current.errorMessage,
                    fetchedAt: current.fetchedAt,
                    isLoading: false
                )
            }
        } catch {
            guard !Task.isCancelled else { return }
            catalogByProvider[provider] = ProviderCatalogState(
                models: provider.fallbackModels,
                isFallback: true,
                errorMessage: error.localizedDescription,
                fetchedAt: nil,
                isLoading: false
            )
        }
    }
}

// MARK: - Smart Auto-Follow Transcript Scroll Area

private struct LCAgentTranscriptScrollView<ComposerContent: View>: View {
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
                                Text("\(LCAgentDisplayHelpers.formatElapsed(from: startedAt, to: context.date)) · Turn \(turnIndex)/\(maxTurns)")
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

// MARK: - Message History Section (Isolated from High-Frequency Token Streaming)

private struct LCAgentMessageHistorySection: View {
    let messages: [LCAgentMessage]
    @Binding var visibleWindowLimit: Int
    let isRunning: Bool
    let availableModelsForRegenerate: [LCAgentModelOption]
    let turnVariantInfo: (UUID) -> (activeIndex: Int, count: Int)?
    let turnFileChanges: (UUID) -> [LCAgentFileChangeSummary]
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

    var body: some View {
        let resultsByCallID = buildToolResultLookup()
        let pairedToolUseIDs = buildPairedToolUseIDs()
        let visibleMessages = filterVisibleMessages(pairedToolUseIDs: pairedToolUseIDs)
        let turnMetadata = buildTurnMetadata(visibleMessages: visibleMessages)
        let lastAssistantID = visibleMessages.last(where: { $0.role == .assistant })?.id
        let lastUserMessageID = messages.last(where: { $0.role == .user })?.id
        let hiddenEarlierCount = max(0, visibleMessages.count - visibleWindowLimit)
        let windowedMessages = hiddenEarlierCount > 0
            ? Array(visibleMessages.suffix(visibleWindowLimit))
            : visibleMessages

        if hiddenEarlierCount > 0 {
            Button {
                visibleWindowLimit += 60
            } label: {
                Label(
                    "Show \(hiddenEarlierCount) earlier \(hiddenEarlierCount == 1 ? "message" : "messages")",
                    systemImage: "arrow.up.circle"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 14)
                .frame(minHeight: 40)
                .background {
                    Capsule()
                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                }
                .overlay {
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }

        ForEach(windowedMessages) { message in
            let turnUserID = turnMetadata.turnUserIDByMessageID[message.id]
            let isFinalInTurn = turnMetadata.finalAssistantIDs.contains(message.id)
            let isStreamingThisMessage = isRunning
                && message.role == .assistant
                && isFinalInTurn
                && turnUserID != nil
                && turnUserID == lastUserMessageID
            let variantInfo = (message.role == .assistant && isFinalInTurn)
                ? turnUserID.flatMap { turnVariantInfo($0) }
                : nil
            let changesForTurn = (message.role == .assistant && isFinalInTurn)
                ? (turnUserID.map { turnFileChanges($0) } ?? [])
                : []

            LCAgentMessageRow(
                message: message,
                toolResultsByCallID: resultsByCallID,
                pairedToolUseIDs: pairedToolUseIDs,
                turnUserMessageID: turnUserID,
                isLatestAssistant: message.id == lastAssistantID,
                isStreamingThisMessage: isStreamingThisMessage,
                variantInfo: variantInfo,
                turnChanges: changesForTurn,
                availableModelsForRegenerate: availableModelsForRegenerate,
                isRunning: isRunning,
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
    }

    private struct TurnMetadata {
        let turnUserIDByMessageID: [UUID: UUID]
        let finalAssistantIDs: Set<UUID>
    }

    private func buildTurnMetadata(visibleMessages: [LCAgentMessage]) -> TurnMetadata {
        var turnUserIDByMessageID: [UUID: UUID] = [:]
        var currentTurnUserID: UUID?

        for message in messages {
            switch message.role {
            case .user:
                currentTurnUserID = message.id
                turnUserIDByMessageID[message.id] = message.id
            case .assistant, .tool:
                if let currentTurnUserID {
                    turnUserIDByMessageID[message.id] = currentTurnUserID
                }
            }
        }

        var lastVisibleAssistantByTurn: [UUID: UUID] = [:]
        for message in visibleMessages where message.role == .assistant {
            if let turnID = turnUserIDByMessageID[message.id] {
                lastVisibleAssistantByTurn[turnID] = message.id
            }
        }

        return TurnMetadata(
            turnUserIDByMessageID: turnUserIDByMessageID,
            finalAssistantIDs: Set(lastVisibleAssistantByTurn.values)
        )
    }

    private func filterVisibleMessages(pairedToolUseIDs: Set<String>) -> [LCAgentMessage] {
        messages.filter { message in
            switch message.role {
            case .user:
                let hasText = !message.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let hasContexts = !(message.attachedContextLabels?.isEmpty ?? true)
                let hasImages = !message.imageBlocks.isEmpty
                return hasText || hasContexts || hasImages
            case .assistant:
                return message.blocks.contains { block in
                    switch block {
                    case .text(let text):
                        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    case .thinking(let thought):
                        return !thought.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    case .providerReasoning(let provider, let text, _, let opaqueData):
                        let hasText = !(text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                        return hasText || provider == "anthropic_redacted" || opaqueData != nil
                    case .toolUse, .image:
                        return true
                    case .toolResult:
                        return false
                    }
                }
            case .tool:
                // Eliminate phantom 12pt vertical gaps from .tool messages already paired into parent tool cards
                return message.blocks.contains { block in
                    if case .toolResult(let payload) = block {
                        return !pairedToolUseIDs.contains(payload.toolUseId)
                    }
                    return false
                }
            }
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

// MARK: - Message Row

private struct LCAgentMessageRow: View {
    let message: LCAgentMessage
    let toolResultsByCallID: [String: LCAgentToolResultPayload]
    let pairedToolUseIDs: Set<String>
    let turnUserMessageID: UUID?
    let isLatestAssistant: Bool
    let isStreamingThisMessage: Bool
    let variantInfo: (activeIndex: Int, count: Int)?
    let turnChanges: [LCAgentFileChangeSummary]
    let availableModelsForRegenerate: [LCAgentModelOption]
    let isRunning: Bool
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

    var body: some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 8) {
            switch message.role {
            case .user:
                LCAgentUserBubble(
                    displayText: message.displayText.trimmingCharacters(in: .whitespacesAndNewlines),
                    attachedContextLabels: message.attachedContextLabels ?? [],
                    imageBlocks: indexedImages(from: message.imageBlocks),
                    createdAt: message.createdAt,
                    wasEdited: message.wasEdited,
                    isRunning: isRunning,
                    onPreviewImage: onPreviewImage,
                    onEdit: {
                        onEditMessage(message.id, message.displayText)
                    },
                    onFork: {
                        onForkSession(message.id)
                    },
                    onDelete: {
                        onDeleteTurn(message.id)
                    }
                )
            case .assistant:
                LCAgentAssistantMessageBody(
                    message: message,
                    toolResultsByCallID: toolResultsByCallID,
                    turnUserMessageID: turnUserMessageID,
                    isLatestAssistant: isLatestAssistant,
                    isStreamingThisMessage: isStreamingThisMessage,
                    variantInfo: variantInfo,
                    turnChanges: turnChanges,
                    availableModelsForRegenerate: availableModelsForRegenerate,
                    isRunning: isRunning,
                    onOpenDump: onOpenDump,
                    onPreviewImage: onPreviewImage,
                    onRegenerateTurn: onRegenerateTurn,
                    onSelectTurnVariant: onSelectTurnVariant,
                    onForkSession: {
                        onForkSession(message.id)
                    },
                    onSelectMessageText: onSelectMessageText,
                    onOpenSessionChanges: onOpenSessionChanges,
                    onOpenFileDiff: onOpenFileDiff,
                    onDelete: {
                        onDeleteTurn(message.id)
                    }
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
                        durationSeconds: nil,
                        onOpenDump: onOpenDump
                    )
                    if let base64 = payload.imageBase64, !base64.isEmpty {
                        let caption = payload.name == "generate_image" ? "Generated Image" : "\(payload.name) output"
                        LCAgentCachedBase64ImageView(
                            base64: base64,
                            caption: caption,
                            contentMode: .fit,
                            maxHeight: 240,
                            cornerRadius: 14,
                            showsExpandBadge: true,
                            onTap: { uiImage in
                                onPreviewImage(uiImage, caption)
                            }
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
    }

    private func indexedImages(
        from raw: [(dataBase64: String, mimeType: String, caption: String?)]
    ) -> [LCAgentImageBlockItem] {
        raw.enumerated().map { index, item in
            LCAgentImageBlockItem(
                id: "\(index)-\(LCAgentImageCache.cacheKey(for: item.dataBase64))",
                dataBase64: item.dataBase64,
                mimeType: item.mimeType,
                caption: item.caption
            )
        }
    }
}

// MARK: - User Message Bubble

private struct LCAgentUserBubble: View {
    let displayText: String
    let attachedContextLabels: [String]
    let imageBlocks: [LCAgentImageBlockItem]
    let createdAt: Date
    let wasEdited: Bool
    let isRunning: Bool
    let onPreviewImage: (UIImage, String?) -> Void
    let onEdit: () -> Void
    let onFork: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 48)

            VStack(alignment: .trailing, spacing: 6) {
                if !attachedContextLabels.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(attachedContextLabels, id: \.self) { label in
                                LCAgentBadgePill(label, systemImage: "paperclip", tint: .accentColor)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }

                if !imageBlocks.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(imageBlocks) { imageItem in
                                LCAgentCachedBase64ImageView(
                                    base64: imageItem.dataBase64,
                                    caption: imageItem.caption,
                                    contentMode: .fill,
                                    maxHeight: 140,
                                    cornerRadius: 14,
                                    onTap: { uiImage in
                                        onPreviewImage(uiImage, imageItem.caption)
                                    }
                                )
                                .frame(maxWidth: 200)
                            }
                        }
                    }
                    .scrollIndicators(.hidden)
                }

                if !displayText.isEmpty {
                    Text(displayText)
                        .font(.body)
                        .foregroundStyle(Color.white)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background {
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(Color.accentColor)
                        }
                }

                LCAgentUserActionFooter(
                    createdAt: createdAt,
                    wasEdited: wasEdited,
                    displayText: displayText,
                    isRunning: isRunning,
                    onEdit: onEdit,
                    onFork: onFork,
                    onDelete: onDelete
                )
            }
            .frame(maxWidth: 480, alignment: .trailing)
        }
        .contextMenu {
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
                Button("Delete Turn", systemImage: "trash", role: .destructive, action: onDelete)
            }
        }
    }
}

private struct LCAgentUserActionFooter: View {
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

// MARK: - Assistant Message Body

private struct LCAgentAssistantMessageBody: View {
    let message: LCAgentMessage
    let toolResultsByCallID: [String: LCAgentToolResultPayload]
    let turnUserMessageID: UUID?
    let isLatestAssistant: Bool
    let isStreamingThisMessage: Bool
    let variantInfo: (activeIndex: Int, count: Int)?
    let turnChanges: [LCAgentFileChangeSummary]
    let availableModelsForRegenerate: [LCAgentModelOption]
    let isRunning: Bool
    let onOpenDump: ((String) -> Void)?
    let onPreviewImage: (UIImage, String?) -> Void
    let onRegenerateTurn: (UUID?, String?) -> Void
    let onSelectTurnVariant: (UUID, Int) -> Void
    let onForkSession: () -> Void
    let onSelectMessageText: (String) -> Void
    let onOpenSessionChanges: () -> Void
    let onOpenFileDiff: (LCAgentFileChangeSummary) -> Void
    let onDelete: () -> Void

    @State private var copyTick = 0
    @State private var copied = false
    @State private var showDetailsPopover = false

    private var indexedBlocks: [LCAgentIndexedBlock] {
        message.blocks.enumerated().map { index, block in
            let stableID: String
            switch block {
            case .toolUse(let call):
                stableID = "tool-\(call.id)"
            case .toolResult(let payload):
                stableID = "result-\(payload.toolUseId)"
            case .thinking:
                stableID = "thinking-\(message.id.uuidString)-\(index)"
            case .providerReasoning(let provider, _, _, _):
                stableID = "provider-reasoning-\(provider)-\(message.id.uuidString)-\(index)"
            case .text:
                stableID = "text-\(message.id.uuidString)-\(index)"
            case .image(let dataBase64, _, _):
                stableID = "image-\(index)-\(LCAgentImageCache.cacheKey(for: dataBase64))"
            }
            return LCAgentIndexedBlock(id: stableID, block: block)
        }
    }

    private var copyableText: String {
        message.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(indexedBlocks) { item in
                switch item.block {
                case .thinking(let thought):
                    let trimmed = thought.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        LCAgentThinkingCard(thinkingText: trimmed, isStreaming: false)
                    }
                case .providerReasoning(let provider, let text, _, let opaqueData):
                    if let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                        LCAgentThinkingCard(thinkingText: trimmed, isStreaming: false)
                    } else if provider == "anthropic_redacted" || opaqueData != nil {
                        LCAgentEncryptedReasoningCapsule()
                    }
                case .text(let text):
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        LCAgentAssistantTextCard(text: trimmed)
                    }
                case .toolUse(let call):
                    let result = toolResultsByCallID[call.id]
                    let dumpId = LCAgentToolCallCard.extractedDumpId(from: call, result: result)
                    LCAgentToolCallCard(
                        toolName: call.name,
                        summary: toolCallSummary(call: call, result: result, extractedDumpId: dumpId),
                        argumentsText: call.inputJSON,
                        outputText: result?.content,
                        isRunning: result == nil,
                        isError: result?.isError ?? false,
                        durationSeconds: nil,
                        dumpId: dumpId,
                        onOpenDump: onOpenDump
                    )
                    if let base64 = result?.imageBase64, !base64.isEmpty {
                        let imageCaption = toolResultImageCaption(for: call)
                        LCAgentCachedBase64ImageView(
                            base64: base64,
                            caption: imageCaption,
                            contentMode: .fit,
                            maxHeight: 240,
                            cornerRadius: 14,
                            showsExpandBadge: true,
                            onTap: { uiImage in
                                onPreviewImage(uiImage, imageCaption)
                            }
                        )
                    }
                case .toolResult:
                    EmptyView()
                case .image(let dataBase64, _, let caption):
                    if !dataBase64.isEmpty {
                        LCAgentCachedBase64ImageView(
                            base64: dataBase64,
                            caption: caption,
                            contentMode: .fit,
                            maxHeight: 240,
                            cornerRadius: 14,
                            showsExpandBadge: true,
                            onTap: { uiImage in
                                onPreviewImage(uiImage, caption)
                            }
                        )
                    }
                }
            }

            if !turnChanges.isEmpty {
                LCAgentTurnChangesChip(
                    changes: turnChanges,
                    onOpenSessionChanges: onOpenSessionChanges,
                    onOpenFileDiff: onOpenFileDiff
                )
            }

            if !isStreamingThisMessage {
                LCAgentAssistantActionFooter(
                    message: message,
                    copyableText: copyableText,
                    variantInfo: variantInfo,
                    isLatestAssistant: isLatestAssistant,
                    isRunning: isRunning,
                    turnUserMessageID: turnUserMessageID,
                    availableModelsForRegenerate: availableModelsForRegenerate,
                    showDetailsPopover: $showDetailsPopover,
                    copyTick: $copyTick,
                    copied: $copied,
                    onSelectVariant: { newIndex in
                        if let turnUserMessageID {
                            onSelectTurnVariant(turnUserMessageID, newIndex)
                        }
                    },
                    onRegenerateTurn: onRegenerateTurn,
                    onSelectText: onSelectMessageText,
                    onForkSession: onForkSession,
                    onDelete: onDelete
                )
            }
        }
        .contextMenu {
            if !copyableText.isEmpty {
                Button("Copy Response", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = copyableText
                    copyTick += 1
                    copied = true
                }
                Button("Select Text", systemImage: "text.cursor") {
                    onSelectMessageText(copyableText)
                }
            }
            if isLatestAssistant && !isRunning {
                Button("Regenerate Response", systemImage: "arrow.clockwise") {
                    onRegenerateTurn(turnUserMessageID, nil)
                }
            }
            if !isRunning {
                Button("Fork Session from Here", systemImage: "arrow.triangle.branch", action: onForkSession)
            }
            Button("Turn Details", systemImage: "info.circle") {
                showDetailsPopover = true
            }
            if !isRunning {
                Button("Delete Turn", systemImage: "trash", role: .destructive, action: onDelete)
            }
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copied = false
        }
    }

    private func toolResultImageCaption(for call: LCAgentToolCall) -> String {
        if call.name == "generate_image" {
            if let prompt = call.decodedArguments()?["prompt"]?.stringValue,
               let cleaned = LCAgentDisplayHelpers.nonEmpty(prompt) {
                return cleaned
            }
            return "Generated Image"
        }
        if call.name.localizedCaseInsensitiveContains("screenshot") {
            return "\(call.name) screenshot"
        }
        return "\(call.name) output"
    }

    private func toolCallSummary(
        call: LCAgentToolCall,
        result: LCAgentToolResultPayload?,
        extractedDumpId: String? = nil
    ) -> String {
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
            if let extractedDumpId {
                return extractedDumpId
            }
            if let appLabel = args["name"]?.stringValue ?? args["bundle_id"]?.stringValue,
               !appLabel.isEmpty {
                return appLabel
            }
        }
        if let extractedDumpId {
            return extractedDumpId
        }
        if let result {
            return result.isError ? "Failed" : "Completed"
        }
        return "Running…"
    }
}

private struct LCAgentAssistantActionFooter: View {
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
            .popover(isPresented: $showDetailsPopover, arrowEdge: .bottom) {
                LCAgentTurnDetailsPopover(message: message)
                    .presentationCompactAdaptation(.popover)
            }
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

private struct LCAgentAssistantTextCard: View {
    let text: String

    var body: some View {
        LCAgentMarkdownView(text: text)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            }
    }
}

// MARK: - Edit & Resend Sheet

private struct LCAgentEditMessageSheet: View {
    @Environment(\.dismiss) private var dismiss

    let initialText: String
    let onSubmit: (String) -> Void

    @State private var draftText = ""

    private var trimmedDraft: String {
        draftText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Editing this message will resend it from this point in the conversation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                TextEditor(text: $draftText)
                    .font(.body)
                    .padding(10)
                    .scrollContentBackground(.hidden)
                    .background {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(uiColor: .secondarySystemGroupedBackground))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
            }
            .navigationTitle("Edit & Resend")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Resend") {
                        onSubmit(trimmedDraft)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(trimmedDraft.isEmpty)
                }
            }
            .onAppear {
                draftText = initialText
            }
        }
    }
}

// MARK: - Floating Liquid Glass Multimodal Composer

private struct LCAgentComposerBar: View {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    @Binding var showContextPopover: Bool
    let providerName: String
    let modelDisplayName: String
    let reasoningEffort: LCAgentReasoningEffort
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
    let needsConfiguration: Bool
    let attachments: [LCAgentComposerAttachment]
    let imageAttachments: [LCAgentImageAttachment]
    let hasExtraSendableContext: Bool
    let queuedSteers: [LCAgentQueuedSteer]
    let isRunning: Bool
    let isCapturingScreenshot: Bool
    let isRecordingVoice: Bool
    let isStartingVoice: Bool
    let voiceBands: [Float]
    let voiceDominantHz: Int
    let supportsVision: Bool
    let composerNotice: String?
    let hasActiveDebugApp: Bool
    let activeDebugAppName: String?
    let activeProject: LCStudioProjectInfo?
    let uniqueEditedFileCount: Int

    let onOpenModelSwitcher: () -> Void
    let onOpenSessionChanges: () -> Void
    let onSelectReasoningEffort: (LCAgentReasoningEffort) -> Void
    let onNewSession: () -> Void
    let onOpenSkillsAndMemory: () -> Void
    let onCaptureDebugScreenshot: () -> Void
    let onPickPhotos: () -> Void
    let onPasteClipboardImage: () -> Void
    let onToggleDebugContext: () -> Void
    let onPickDump: () -> Void
    let onToggleProjectContext: () -> Void
    let onRemoveAttachment: (String) -> Void
    let onRemoveImageAttachment: (UUID) -> Void
    let onPreviewImage: (UIImage, String?) -> Void
    let onRemoveQueuedSteer: (UUID) -> Void
    let onDismissNotice: () -> Void
    let onToggleVoiceInput: () -> Void
    let onSend: () -> Void
    let onCancel: () -> Void

    @ScaledMetric(relativeTo: .caption) private var contextRingSize: CGFloat = 14

    private var hasText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSend: Bool {
        hasText || !imageAttachments.isEmpty || hasExtraSendableContext
    }

    private var usageRatio: Double {
        let window = max(contextWindow, 1)
        return min(1.0, Double(activeContextTokens) / Double(window))
    }

    private var usagePercent: Int {
        Int((usageRatio * 100).rounded())
    }

    private var usageTint: Color {
        if usageRatio >= 0.90 {
            return .red
        }
        if usageRatio >= 0.75 {
            return .orange
        }
        return .accentColor
    }

    private var compactContextLabel: String {
        let usedText: String
        if activeContextTokens == 0 {
            usedText = "0"
        } else {
            let raw = LCAgentDisplayHelpers.formatTokenCount(activeContextTokens, includeUnit: false)
            let formatted = raw
                .replacingOccurrences(of: ".0k", with: "k")
                .replacingOccurrences(of: ".0M", with: "M")
            usedText = isActiveContextEstimated ? "~\(formatted)" : formatted
        }
        guard contextWindow > 0 else {
            return usedText
        }
        let limitText = LCAgentDisplayHelpers.formatContextWindow(contextWindow)
        return "\(usedText)/\(limitText)"
    }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                if let composerNotice {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                        Text(composerNotice)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .lineLimit(4)
                        Spacer(minLength: 4)
                        Button(action: onDismissNotice) {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss notice")
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 4)
                    .padding(.vertical, 4)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 12)
                }

                if !queuedSteers.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(queuedSteers) { steer in
                                LCAgentQueuedSteerChip(
                                    text: steer.text.isEmpty ? "Queued attachment" : steer.text
                                ) {
                                    onRemoveQueuedSteer(steer.id)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                    .scrollIndicators(.hidden)
                }

                if !imageAttachments.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ScrollView(.horizontal) {
                            HStack(spacing: 8) {
                                ForEach(imageAttachments, id: \.id) { attachment in
                                    ZStack(alignment: .topTrailing) {
                                        LCAgentCachedBase64ImageView(
                                            base64: attachment.dataBase64,
                                            caption: attachment.caption,
                                            contentMode: .fill,
                                            maxHeight: 58,
                                            cornerRadius: 12,
                                            onTap: { uiImage in
                                                onPreviewImage(uiImage, attachment.caption)
                                            }
                                        )
                                        .frame(width: 58, height: 58)
                                        .clipped()

                                        Button {
                                            onRemoveImageAttachment(attachment.id)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .font(.subheadline)
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, .black.opacity(0.75))
                                                .frame(minWidth: 44, minHeight: 44)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .offset(x: 12, y: -12)
                                        .accessibilityLabel("Remove attached image")
                                    }
                                    .padding(.top, 10)
                                    .padding(.trailing, 8)
                                }
                            }
                            .padding(.horizontal, 14)
                        }
                        .scrollIndicators(.hidden)

                        if !supportsVision {
                            Label(
                                "Current model may not support vision inputs. Switch to a Vision model for best results.",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 16)
                        }
                    }
                }

                let dumpAttachments = attachments.filter { $0.id.hasPrefix("context.dump.") }
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        // 1. Model Picker Pill
                        Button(action: onOpenModelSwitcher) {
                            HStack(spacing: 5) {
                                Image(systemName: needsConfiguration ? "key.fill" : "sparkles")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(needsConfiguration ? Color.orange : Color.accentColor)
                                    .accessibilityHidden(true)

                                Text(modelDisplayName)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)

                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .background {
                                ZStack {
                                    Capsule()
                                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                                    Capsule()
                                        .fill(needsConfiguration ? Color.orange.opacity(0.12) : Color.accentColor.opacity(0.06))
                                }
                            }
                            .overlay {
                                Capsule()
                                    .strokeBorder(
                                        needsConfiguration ? Color.orange.opacity(0.38) : Color.primary.opacity(0.10),
                                        lineWidth: 0.75
                                    )
                            }
                            .frame(minHeight: 44)
                            .fixedSize(horizontal: true, vertical: false)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityLabel("Active model \(modelDisplayName) on \(providerName)")
                        .accessibilityHint("Opens quick model and provider switcher.")
                        .accessibilityShowsLargeContentViewer {
                            Label(modelDisplayName, systemImage: needsConfiguration ? "key.fill" : "sparkles")
                        }

                        // 1b. Quick Reasoning Effort Pill (Menu)
                        Menu {
                            Section("Thinking & Reasoning Effort") {
                                ForEach(LCAgentReasoningEffort.allCases) { effort in
                                    Button {
                                        onSelectReasoningEffort(effort)
                                    } label: {
                                        if effort == reasoningEffort {
                                            Label {
                                                Text(effort.displayName)
                                                Text(effort.subtitle)
                                            } icon: {
                                                Image(systemName: "checkmark")
                                            }
                                        } else {
                                            Text(effort.displayName)
                                            Text(effort.subtitle)
                                        }
                                    }
                                }
                            }
                        } label: {
                            let isDisabled = reasoningEffort.isDisabled
                            let isAuto = reasoningEffort == .auto
                            HStack(spacing: 5) {
                                ZStack {
                                    Image(systemName: "brain")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(isDisabled ? Color.secondary.opacity(0.65) : Color.purple)
                                    if isDisabled {
                                        Rectangle()
                                            .fill(Color.secondary)
                                            .frame(width: 14, height: 1.3)
                                            .rotationEffect(.degrees(-35))
                                    }
                                }
                                .accessibilityHidden(true)

                                Text(reasoningEffort.shortLabel)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isDisabled ? Color.secondary : Color.primary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)

                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background {
                                ZStack {
                                    Capsule()
                                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                                    if !isDisabled {
                                        Capsule()
                                            .fill(Color.purple.opacity(isAuto ? 0.11 : 0.08))
                                    }
                                }
                            }
                            .overlay {
                                Capsule()
                                    .strokeBorder(
                                        isDisabled
                                            ? Color.primary.opacity(0.08)
                                            : Color.purple.opacity(isAuto ? 0.34 : 0.24),
                                        lineWidth: 0.75
                                    )
                            }
                            .frame(minHeight: 44)
                            .fixedSize(horizontal: true, vertical: false)
                            .contentShape(Capsule())
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityLabel("Thinking effort \(reasoningEffort.displayName), \(reasoningEffort.subtitle)")
                        .accessibilityHint("Changes reasoning and thinking effort level.")
                        .accessibilityShowsLargeContentViewer {
                            Label("Thinking: \(reasoningEffort.displayName)", systemImage: "brain")
                        }

                        // 2. Context Window Pill & Upward Popover
                        Button {
                            showContextPopover = true
                        } label: {
                            let ringDiameter = min(contextRingSize, 22)
                            HStack(spacing: 5) {
                                ZStack {
                                    Circle()
                                        .stroke(Color.primary.opacity(0.14), lineWidth: 2.2)
                                    Circle()
                                        .trim(from: 0, to: max(usageRatio, activeContextTokens > 0 ? 0.04 : 0))
                                        .stroke(usageTint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                                        .rotationEffect(.degrees(-90))
                                }
                                .frame(width: ringDiameter, height: ringDiameter)
                                .accessibilityHidden(true)

                                Text(compactContextLabel)
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(usageRatio >= 0.75 ? usageTint : Color.primary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)

                                if lastTurnCacheHitPercent > 0 {
                                    Text("· \(lastTurnCacheHitPercent)%")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.green)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                        .accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background {
                                ZStack {
                                    Capsule()
                                        .fill(Color(uiColor: .secondarySystemGroupedBackground))
                                    if usageRatio >= 0.75 {
                                        Capsule()
                                            .fill(usageTint.opacity(0.12))
                                    }
                                }
                            }
                            .overlay {
                                Capsule()
                                    .strokeBorder(
                                        usageRatio >= 0.75 ? usageTint.opacity(0.38) : Color.primary.opacity(0.10),
                                        lineWidth: 0.75
                                    )
                            }
                            .frame(minHeight: 44)
                            .fixedSize(horizontal: true, vertical: false)
                            .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                        .accessibilityLabel(
                            lastTurnCacheHitPercent > 0
                                ? "Active context \(usagePercent) percent, \(activeContextTokens) of \(contextWindow) tokens, \(lastTurnCacheHitPercent) percent cached"
                                : "Active context \(usagePercent) percent, \(activeContextTokens) of \(contextWindow) tokens"
                        )
                        .accessibilityHint("Shows active context window, prompt cache savings, and session totals.")
                        .accessibilityShowsLargeContentViewer {
                            Label("Context \(usagePercent)%", systemImage: "gauge.with.dots.needle.67percent")
                        }
                        .popover(isPresented: $showContextPopover, arrowEdge: .bottom) {
                            LCAgentContextUsagePopover(
                                modelDisplayName: modelDisplayName,
                                activeContextTokens: activeContextTokens,
                                isActiveContextEstimated: isActiveContextEstimated,
                                lastTurnCacheReadTokens: lastTurnCacheReadTokens,
                                lastTurnCacheHitPercent: lastTurnCacheHitPercent,
                                inputTokens: inputTokens,
                                outputTokens: outputTokens,
                                cacheReadTokens: cacheReadTokens,
                                cacheWriteTokens: cacheWriteTokens,
                                reasoningTokens: reasoningTokens,
                                estimatedCostUSD: estimatedCostUSD,
                                contextWindow: contextWindow,
                                usageRatio: usageRatio,
                                usageTint: usageTint,
                                onStartFreshSession: {
                                    showContextPopover = false
                                    onNewSession()
                                }
                            )
                            .presentationCompactAdaptation(.popover)
                        }

                        // 2b. Session Changes Pill (works in both full-sheet & floating overlay)
                        if uniqueEditedFileCount > 0 {
                            Button(action: onOpenSessionChanges) {
                                HStack(spacing: 5) {
                                    Image(systemName: "doc.badge.gearshape")
                                        .font(.caption.weight(.semibold))
                                        .accessibilityHidden(true)
                                    Text("Changes (\(uniqueEditedFileCount))")
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                        .lineLimit(1)
                                }
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background {
                                    Capsule()
                                        .fill(Color.accentColor.opacity(0.14))
                                }
                                .overlay {
                                    Capsule()
                                        .strokeBorder(Color.accentColor.opacity(0.32), lineWidth: 0.75)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityLabel("Session changes, \(uniqueEditedFileCount) edited files")
                            .accessibilityHint("Opens all edited files for this session.")
                        }

                        // 3. Pick Dump Pill
                        LCAgentQuickContextPill(
                            title: "Pick Dump",
                            systemImage: "cpu.fill",
                            isSelected: !dumpAttachments.isEmpty,
                            action: onPickDump
                        )

                        // 4. Active Debug App Pill
                        if hasActiveDebugApp {
                            let isAttached = attachments.contains { $0.id == "context.debug.active" }
                            LCAgentQuickContextPill(
                                title: activeDebugAppName ?? "Active Debug App",
                                systemImage: "ladybug.fill",
                                isSelected: isAttached,
                                action: onToggleDebugContext
                            )
                        }

                        // 5. Active Project Pill
                        if let activeProject {
                            let isAttached = attachments.contains { $0.id == "context.project.\(activeProject.id)" }
                            LCAgentQuickContextPill(
                                title: activeProject.name,
                                systemImage: "folder.fill",
                                isSelected: isAttached,
                                action: onToggleProjectContext
                            )
                        }

                        // 6. Removable Attached Dump Chips
                        ForEach(dumpAttachments) { attachment in
                            HStack(spacing: 2) {
                                Image(systemName: attachment.systemImage)
                                    .font(.caption.weight(.semibold))
                                    .accessibilityHidden(true)
                                Text(attachment.label)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                Button {
                                    onRemoveAttachment(attachment.id)
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(attachment.label) context")
                            }
                            .foregroundStyle(.tint)
                            .padding(.leading, 10)
                            .background {
                                Capsule()
                                    .fill(Color.accentColor.opacity(0.14))
                                    .padding(.vertical, 6)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(.horizontal, 14)
                }
                .scrollIndicators(.hidden)

                // Real-time Hz Voice Waveform strip while dictating
                if isRecordingVoice && !isStartingVoice {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                        Text("Listening")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red)
                        LCAgentLiveVoiceWaveformView(
                            bands: voiceBands,
                            dominantHz: voiceDominantHz,
                            tint: .red,
                            barWidth: 3,
                            barSpacing: 2.5,
                            maxBarHeight: 18,
                            minBarHeight: 4,
                            showHzLabel: true
                        )
                        Spacer(minLength: 4)
                        Button("Stop") {
                            onToggleVoiceInput()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Floating Liquid Glass Input Capsule
                HStack(alignment: .bottom, spacing: 6) {
                    // Leading + Multimodal & Context Attachment Menu (44x44 target)
                    Menu {
                        Button {
                            onCaptureDebugScreenshot()
                        } label: {
                            Label("Capture Debug App Screenshot", systemImage: "camera.viewfinder")
                        }

                        Button {
                            onPickPhotos()
                        } label: {
                            Label("Photo Library", systemImage: "photo.on.rectangle")
                        }

                        Button {
                            onPasteClipboardImage()
                        } label: {
                            Label("Paste Image from Clipboard", systemImage: "doc.on.clipboard")
                        }

                        Divider()

                        if hasActiveDebugApp {
                            let isAttached = attachments.contains { $0.id == "context.debug.active" }
                            Button {
                                onToggleDebugContext()
                            } label: {
                                Label(
                                    isAttached ? "Detach Debug Session" : "Attach Debug Session",
                                    systemImage: "ladybug.fill"
                                )
                            }
                        }

                        if let activeProject {
                            let isAttached = attachments.contains { $0.id == "context.project.\(activeProject.id)" }
                            Button {
                                onToggleProjectContext()
                            } label: {
                                Label(
                                    isAttached ? "Detach \(activeProject.name)" : "Attach \(activeProject.name)",
                                    systemImage: "folder.fill"
                                )
                            }
                        }

                        Button {
                            onPickDump()
                        } label: {
                            Label("Attach Binary Dump…", systemImage: "cpu.fill")
                        }

                        Divider()

                        Button {
                            onOpenSkillsAndMemory()
                        } label: {
                            Label("Skills & Memory…", systemImage: "wand.and.stars")
                        }
                    } label: {
                        Group {
                            if isCapturingScreenshot {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "plus")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                            }
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                    }
                    .disabled(isCapturingScreenshot)
                    .accessibilityLabel("Attach image or workspace context")

                    TextField(
                        isStartingVoice
                            ? "Starting voice input…"
                            : (isRecordingVoice
                                ? "Listening…"
                                : (isRunning ? "Queue steering note for active run…" : "Ask Studio Agent… (/ or @)")),
                        text: $text,
                        axis: .vertical
                    )
                    .textFieldStyle(.plain)
                    .font(.body)
                    .lineLimit(1...5)
                    .focused(isFocused)
                    .submitLabel(.return)
                    .padding(.vertical, 10)

                    HStack(spacing: 0) {
                        Button(action: onToggleVoiceInput) {
                            Image(systemName: isRecordingVoice ? "stop.circle.fill" : "mic")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(isRecordingVoice ? Color.red : Color.secondary)
                                .frame(width: 38, height: 38)
                                .background {
                                    Circle()
                                        .fill(isRecordingVoice ? Color.red.opacity(0.14) : Color.clear)
                                }
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isRecordingVoice ? "Stop Dictation" : "Voice Input")

                        if isRunning {
                            if canSend {
                                Button(action: onSend) {
                                    Image(systemName: "arrow.turn.down.right")
                                        .font(.body.weight(.bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 38, height: 38)
                                        .background {
                                            Circle()
                                                .fill(Color.accentColor)
                                        }
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Queue Steering Message")
                            }

                            Button(action: onCancel) {
                                Image(systemName: "stop.fill")
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 38, height: 38)
                                    .background {
                                        Circle()
                                            .fill(Color.red)
                                    }
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Stop Agent Run")
                        } else {
                            Button(action: onSend) {
                                Image(systemName: "arrow.up")
                                    .font(.body.weight(.bold))
                                    .foregroundStyle(canSend ? Color.white : Color.secondary)
                                    .frame(width: 38, height: 38)
                                    .background {
                                        Circle()
                                            .fill(canSend ? Color.accentColor : Color.primary.opacity(0.12))
                                    }
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!canSend)
                            .accessibilityLabel("Send Message")
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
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
                    .font(.caption.weight(.semibold))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background {
                Capsule()
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        isSelected ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08),
                        lineWidth: 0.75
                    )
            }
            .frame(minHeight: 44)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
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
                            .frame(minHeight: 44)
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
