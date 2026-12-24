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


import PhotosUI
import SwiftUI
import UIKit

struct LCAgentComposerAttachment: Identifiable, Equatable, Hashable {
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

    @EnvironmentObject var sharedModel: SharedModel
    let manager = LCAgentSessionManager.shared
    let dumpStore = LCDumpStore.shared
    let voiceController = LCAgentVoiceInputController.shared
    let overlayManager = LCAgentOverlayManager.shared

    static let maxImageAttachments = 6
    static let chatVoiceOwnerID = "chat_view"

    @State var composerText = ""
    @State var voiceBaseDraft = ""
    @State var attachments: [LCAgentComposerAttachment] = []
    @State var imageAttachments: [LCAgentImageAttachment] = []
    @State var attachedMentions: [LCAgentContextMention] = []
    @State var activeInvokedSkill: LCAgentSkillMetadata?
    @State var slashSuggestions: [LCAgentSlashSuggestion] = []
    @State var mentionSuggestions: [LCAgentContextMention] = []
    @State var dismissedPaletteInput: String?
    @State private var showPhotosPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State var isCapturingScreenshot = false
    @State var composerNotice: String?

    @State var showModelSwitcherSheet = false
    @State var showSessionsSheet = false
    @State private var showCheckpointsSheet = false
    @State private var showReviewSheet = false
    @State var showSettingsSheet = false
    @State private var showDumpPickerSheet = false
    @State private var showSessionChangesSheet = false
    @State private var selectedDiffFilePath: String?
    @State var showContextPopover = false
    @State var skillsMemorySheetTab: LCAgentSkillsAndMemoryTab?
    @State private var previewImageItem: LCAgentImagePreviewItem?
    @State private var editingMessageDraft: LCAgentEditMessageDraft?
    @State private var textSelectionDraft: LCAgentTextSelectionDraft?
    @State private var isTransitioningToFloating = false
    @FocusState var isComposerFocused: Bool

    var activeProjectRoot: URL? {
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

                    Menu {
                        ForEach(LCAgentMode.allCases) { mode in
                            Button {
                                setAgentMode(mode)
                            } label: {
                                Label(mode.displayName, systemImage: mode.iconName)
                            }
                        }
                    } label: {
                        Label(manager.config.agentMode.displayName, systemImage: manager.config.agentMode.iconName)
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 44)
                    }
                    .accessibilityLabel("Agent mode: \(manager.config.agentMode.displayName)")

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
}
