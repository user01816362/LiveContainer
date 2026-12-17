//
//  LCAgentChatView.swift
//  LiveContainerSwiftUI
//
//  Liquid Glass AI Agent chat workspace: tappable quick model/provider switcher
//  and context usage header chrome, isolated zero-jank live streaming section
//  with elapsed timer, smart auto-follow scroll with floating Liquid Glass
//  Jump-to-Latest pill, structured Markdown & syntax-highlighted responses,
//  off-main cached multimodal image attachments & debug screenshot capture,
//  interactive ask_user cards, contextual recovery banners, message actions,
//  and a floating Liquid Glass composer hosted via safeAreaInset.
//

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

// MARK: - Main Chat View

struct LCAgentChatView: View {
    var onOpenFileInIDE: ((String) -> Void)? = nil

    @EnvironmentObject private var sharedModel: SharedModel
    private let manager = LCAgentSessionManager.shared
    private let dumpStore = LCDumpStore.shared

    @State private var composerText = ""
    @State private var attachments: [LCAgentComposerAttachment] = []
    @State private var imageAttachments: [LCAgentImageAttachment] = []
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
    @State private var previewImageItem: LCAgentImagePreviewItem?
    @State private var editingMessageDraft: LCAgentEditMessageDraft?
    @FocusState private var isComposerFocused: Bool

    var body: some View {
        let thread = LCAgentDisplayHelpers.unwrapThread(manager.currentThread)
        let activeProject = manager.projects.first { $0.id == manager.activeProjectId }
        let needsConfiguration = !manager.hasConfiguredCredentials
        let activeModelName = manager.activeModelOption?.displayName ?? manager.config.selectedModelID
        let supportsVision = manager.activeModelOption?.supportsVision ?? true

        VStack(spacing: 0) {
            LCAgentChatHeaderBar(
                providerName: manager.config.activeProvider.displayName,
                modelDisplayName: activeModelName,
                activeProjectName: activeProject?.name,
                inputTokens: thread?.totalInputTokens ?? 0,
                outputTokens: thread?.totalOutputTokens ?? 0,
                cacheReadTokens: manager.currentThreadCacheReadTokens,
                estimatedCostUSD: manager.currentThreadCostUSD,
                contextWindow: manager.activeContextWindow,
                reviewFindingsCount: manager.reviewFindings.count,
                needsConfiguration: needsConfiguration,
                onOpenModelSwitcher: { showModelSwitcherSheet = true },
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
                pendingQuestions: manager.pendingQuestions,
                wasInterrupted: thread?.wasInterrupted ?? false,
                lastError: thread?.lastError,
                lastErrorKind: manager.lastErrorKind,
                needsConfiguration: needsConfiguration,
                activeProject: activeProject,
                activeDebugAppName: sharedModel.activeDebugApp?.displayName,
                latestDumpName: dumpStore.entries.first?.displayName,
                onSelectStarterPrompt: { prompt in
                    composerText = prompt
                    isComposerFocused = true
                },
                onOpenSettings: { showSettingsSheet = true },
                onOpenModelSwitcher: { showModelSwitcherSheet = true },
                onNewSession: {
                    manager.createNewSession(projectId: manager.activeProjectId)
                },
                onOpenFileInIDE: onOpenFileInIDE,
                onPreviewImage: { image, caption in
                    previewImageItem = LCAgentImagePreviewItem(image: image, caption: caption)
                },
                onEditMessage: { messageID, existingText in
                    editingMessageDraft = LCAgentEditMessageDraft(id: messageID, originalText: existingText)
                },
                onRegenerateLast: {
                    manager.regenerateLastAssistantTurn()
                },
                onDeleteTurn: { messageID in
                    manager.deleteTurn(startingAt: messageID)
                },
                onSubmitQuestionAnswers: { answers in
                    manager.submitQuestionAnswers(answers)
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
                LCAgentComposerBar(
                    text: $composerText,
                    isFocused: $isComposerFocused,
                    attachments: attachments,
                    imageAttachments: imageAttachments,
                    queuedSteers: manager.queuedSteers,
                    isRunning: manager.isRunning,
                    isCapturingScreenshot: isCapturingScreenshot,
                    supportsVision: supportsVision,
                    composerNotice: composerNotice,
                    hasActiveDebugApp: (DataManager.shared.model.activeDebugManager ?? sharedModel.activeDebugManager) != nil,
                    activeDebugAppName: sharedModel.activeDebugApp?.displayName,
                    activeProject: activeProject,
                    onCaptureDebugScreenshot: {
                        Task { await captureDebugAppScreenshot() }
                    },
                    onPickPhotos: { showPhotosPicker = true },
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
                    onDismissNotice: { composerNotice = nil },
                    onSend: sendOrSteerPrompt,
                    onCancel: {
                        manager.cancelRun()
                    }
                )
            }
        }
        .photosPicker(
            isPresented: $showPhotosPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: 4,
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
            try? await Task.sleep(for: .seconds(3.5))
            composerNotice = nil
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
        .onAppear {
            consumeInitialPromptIfNeeded()
        }
        .onChange(of: sharedModel.studioInitialPrompt) { _, _ in
            consumeInitialPromptIfNeeded()
        }
    }

    // MARK: - Composer & Multimodal Actions

    private func sendOrSteerPrompt() {
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !imageAttachments.isEmpty else { return }

        let payloads = attachments.map(\.contextPayload)
        let pendingImages = imageAttachments
        composerText = ""
        attachments.removeAll()
        imageAttachments.removeAll()
        isComposerFocused = false

        manager.sendPrompt(trimmed, contextAttachments: payloads, imageAttachments: pendingImages)
    }

    private func captureDebugAppScreenshot() async {
        guard let debugManager = DataManager.shared.model.activeDebugManager ?? sharedModel.activeDebugManager else {
            composerNotice = "No active Debug Studio app is running. Launch an app in Debug Mode to capture a screenshot."
            return
        }

        isCapturingScreenshot = true
        defer { isCapturingScreenshot = false }

        do {
            let result = try await debugManager.captureScreenshot(includeTree: false, maxWidth: 1080)
            guard !result.pngBase64.isEmpty else {
                composerNotice = "Debug app returned an empty screenshot."
                return
            }
            let appLabel = sharedModel.activeDebugApp?.displayName ?? "Debug App"
            imageAttachments.append(
                LCAgentImageAttachment(
                    dataBase64: result.pngBase64,
                    mimeType: "image/png",
                    caption: "\(appLabel) (\(result.width)×\(result.height))"
                )
            )
        } catch {
            composerNotice = "Screenshot failed: \(error.localizedDescription)"
        }
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) async {
        for item in items {
            do {
                if let rawData = try await item.loadTransferable(type: Data.self),
                   let base64 = await LCAgentImageProcessor.encodeDownscaledJPEG(from: rawData) {
                    imageAttachments.append(
                        LCAgentImageAttachment(
                            dataBase64: base64,
                            mimeType: "image/jpeg",
                            caption: nil
                        )
                    )
                }
            } catch {
                composerNotice = "Could not load selected photo: \(error.localizedDescription)"
            }
        }
    }

    private func pasteClipboardImage() async {
        guard let image = UIPasteboard.general.image else {
            composerNotice = "No image found on the clipboard."
            return
        }
        if let base64 = await LCAgentImageProcessor.encodeDownscaledJPEG(from: image) {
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
}

// MARK: - Off-Main Image Downscaler & JPEG Encoder

private enum LCAgentImageProcessor {
    static func encodeDownscaledJPEG(
        from rawData: Data,
        maxDimension: CGFloat = 1280,
        quality: CGFloat = 0.8
    ) async -> String? {
        await Task.detached(priority: .userInitiated) {
            guard let image = UIImage(data: rawData) else { return nil }
            return downscaleAndEncode(image, maxDimension: maxDimension, quality: quality)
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

// MARK: - Chat Header Bar (Liquid Glass Floating Chrome)

private struct LCAgentChatHeaderBar: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let providerName: String
    let modelDisplayName: String
    let activeProjectName: String?
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let estimatedCostUSD: Double
    let contextWindow: Int
    let reviewFindingsCount: Int
    let needsConfiguration: Bool
    let onOpenModelSwitcher: () -> Void
    let onOpenSessions: () -> Void
    let onOpenCheckpoints: () -> Void
    let onOpenReview: () -> Void
    let onOpenSettings: () -> Void
    let onNewSession: () -> Void

    @State private var showContextPopover = false

    private var totalTokens: Int {
        inputTokens + outputTokens
    }

    private var usageRatio: Double {
        let window = max(contextWindow, 1)
        return min(1.0, Double(totalTokens) / Double(window))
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

    var body: some View {
        HStack(spacing: 8) {
            // Tappable Quick Model & Provider Switcher Pill
            Button(action: onOpenModelSwitcher) {
                HStack(spacing: 6) {
                    Image(systemName: needsConfiguration ? "key.fill" : "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(needsConfiguration ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(modelDisplayName)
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
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .glassEffect(.regular.interactive(), in: .capsule)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .accessibilityLabel("Active model \(modelDisplayName) on \(providerName)")
            .accessibilityHint("Opens quick model and provider switcher.")

            Spacer(minLength: 2)

            // Context Usage Pill & Popover
            Button {
                showContextPopover = true
            } label: {
                HStack(spacing: 5) {
                    ZStack {
                        Circle()
                            .stroke(Color.primary.opacity(0.14), lineWidth: 2.2)
                        Circle()
                            .trim(from: 0, to: max(usageRatio, totalTokens > 0 ? 0.04 : 0))
                            .stroke(usageTint, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 14, height: 14)
                    .accessibilityHidden(true)

                    Text(
                        totalTokens > 0
                            ? LCAgentDisplayHelpers.formatTokenCount(totalTokens, includeUnit: false)
                            : LCAgentDisplayHelpers.formatContextWindow(contextWindow)
                    )
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(usageRatio >= 0.75 ? usageTint : Color.primary)
                    .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(minWidth: 44, minHeight: 44)
                .glassEffect(.regular.interactive(), in: .capsule)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Context usage \(usagePercent) percent, \(totalTokens) of \(contextWindow) tokens")
            .accessibilityHint("Shows detailed token breakdown and session reset options.")
            .popover(isPresented: $showContextPopover, arrowEdge: .top) {
                LCAgentContextUsagePopover(
                    modelDisplayName: modelDisplayName,
                    inputTokens: inputTokens,
                    outputTokens: outputTokens,
                    cacheReadTokens: cacheReadTokens,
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

            // Right Action Cluster (44x44 touch targets)
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 0) {
                    if horizontalSizeClass == .regular {
                        Button(action: onOpenSessions) {
                            Image(systemName: "clock")
                                .font(.subheadline)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Session History")

                        Button(action: onOpenCheckpoints) {
                            Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                                .font(.subheadline)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Workspace Checkpoints")

                        Button(action: onOpenReview) {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "checkmark.shield")
                                    .font(.subheadline)
                                    .frame(minWidth: 44, minHeight: 44)
                                if reviewFindingsCount > 0 {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 8, height: 8)
                                        .offset(x: -9, y: 10)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(reviewFindingsCount > 0 ? "Fresh-Eyes Review, \(reviewFindingsCount) findings" : "Fresh-Eyes Review")

                        Button(action: onNewSession) {
                            Image(systemName: "square.and.pencil")
                                .font(.subheadline)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("New Agent Session")
                    } else {
                        Button(action: onNewSession) {
                            Image(systemName: "square.and.pencil")
                                .font(.subheadline)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("New Agent Session")

                        Menu {
                            Button("Session History", systemImage: "clock", action: onOpenSessions)
                            Button("Workspace Checkpoints", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90", action: onOpenCheckpoints)
                            Button(
                                reviewFindingsCount > 0 ? "Fresh-Eyes Review (\(reviewFindingsCount))" : "Fresh-Eyes Review",
                                systemImage: "checkmark.shield",
                                action: onOpenReview
                            )
                            Divider()
                            Button("Provider & Auth Settings", systemImage: "slider.horizontal.3", action: onOpenSettings)
                        } label: {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "ellipsis")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(minWidth: 44, minHeight: 44)
                                if reviewFindingsCount > 0 {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 8, height: 8)
                                        .offset(x: -9, y: 11)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(reviewFindingsCount > 0 ? "Agent tools menu, \(reviewFindingsCount) review findings" : "Agent tools menu")
                    }
                }
                .foregroundStyle(.primary)
                .glassEffect(.regular, in: .capsule)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

private struct LCAgentContextUsagePopover: View {
    let modelDisplayName: String
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let estimatedCostUSD: Double
    let contextWindow: Int
    let usageRatio: Double
    let usageTint: Color
    let onStartFreshSession: () -> Void

    private var totalTokens: Int {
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
                popoverRow(label: "Input Tokens", value: inputTokens.formatted())
                popoverRow(label: "Output Tokens", value: outputTokens.formatted())
                if cacheReadTokens > 0 {
                    popoverRow(label: "Cached Reads", value: cacheReadTokens.formatted(), valueTint: .green)
                }
                popoverRow(label: "Total Used", value: totalTokens.formatted())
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
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .tint(usageTint)
            } else {
                Button(action: onStartFreshSession) {
                    Label("Start Fresh Session", systemImage: "square.and.pencil")
                        .font(.subheadline.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 36)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .frame(width: 270)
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

    @State private var selectedProvider: LCAgentProviderKind = LCAgentSessionManager.shared.config.activeProvider
    @State private var searchText = ""

    private var previewConfig: LCAgentProviderConfig {
        var cfg = manager.config
        cfg.activeProvider = selectedProvider
        return cfg
    }

    private var providerModels: [LCAgentModelOption] {
        let fetched = manager.availableModels.filter { $0.provider == selectedProvider }
        return fetched.isEmpty ? selectedProvider.fallbackModels : fetched
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredModels: [LCAgentModelOption] {
        if trimmedSearch.isEmpty {
            return providerModels
        }
        return providerModels.filter { model in
            model.displayName.localizedCaseInsensitiveContains(trimmedSearch)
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
        return previewConfig.selectedModelID
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Horizontal provider chips with cached credential status dots
                ScrollViewReader { providerProxy in
                    ScrollView(.horizontal, showsIndicators: false) {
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
                                            .fill(isChosen ? Color.accentColor.opacity(0.16) : Color(.secondarySystemGroupedBackground))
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

                List {
                    // Live / Fallback status header
                    Section {
                        if manager.isLoadingModels {
                            HStack(spacing: 10) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Fetching models from \(selectedProvider.displayName)…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } else if manager.isUsingFallbackModels {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Showing Built-in Defaults")
                                        .font(.caption.weight(.semibold))
                                    Text(manager.modelFetchError ?? "Configure credentials or retry to load live models.")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                Spacer(minLength: 6)
                                Button("Retry") {
                                    Task {
                                        await manager.refreshModels(configOverride: previewConfig, force: true)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        } else {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                                    .accessibilityHidden(true)
                                Text("\(providerModels.count) live models")
                                    .font(.caption.weight(.semibold))
                                Spacer()
                                if let fetchedAt = manager.lastModelsFetchedAt {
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
                        if filteredModels.isEmpty && !manager.isLoadingModels {
                            ContentUnavailableView.search(text: searchText)
                                .listRowBackground(Color.clear)
                        } else {
                            ForEach(filteredModels) { model in
                                LCAgentModelPickerRow(
                                    displayName: model.displayName,
                                    modelID: model.id,
                                    contextWindow: model.contextWindow,
                                    supportsThinking: model.supportsThinking,
                                    supportsVision: model.supportsVision,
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
                        Task {
                            await manager.refreshModels(configOverride: previewConfig, force: true)
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(manager.isLoadingModels)
                    .accessibilityLabel("Refresh Models")
                }
            }
            .task(id: selectedProvider) {
                await manager.refreshModels(configOverride: previewConfig, force: false)
            }
            .onDisappear {
                if selectedProvider != manager.config.activeProvider {
                    Task {
                        await manager.refreshModels(force: false)
                    }
                }
            }
        }
    }
}

// MARK: - Smart Auto-Follow Transcript Scroll Area

private struct LCAgentTranscriptScrollView<ComposerContent: View>: View {
    let messages: [LCAgentMessage]
    let fileChanges: [LCAgentFileChangeSummary]
    let isRunning: Bool
    let pendingQuestions: [LCAgentQuestion]
    let wasInterrupted: Bool
    let lastError: String?
    let lastErrorKind: LCAgentErrorKind?
    let needsConfiguration: Bool
    let activeProject: LCStudioProjectInfo?
    let activeDebugAppName: String?
    let latestDumpName: String?

    let onSelectStarterPrompt: (String) -> Void
    let onOpenSettings: () -> Void
    let onOpenModelSwitcher: () -> Void
    let onNewSession: () -> Void
    let onOpenFileInIDE: ((String) -> Void)?
    let onPreviewImage: (UIImage, String?) -> Void
    let onEditMessage: (UUID, String) -> Void
    let onRegenerateLast: () -> Void
    let onDeleteTurn: (UUID) -> Void
    let onSubmitQuestionAnswers: ([String: String]) -> Void
    let onResumeInterrupted: () -> Void
    let onRetryLastTurn: () -> Void
    let onDismissError: () -> Void
    @ViewBuilder let composerContent: () -> ComposerContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isFollowingBottom = true
    @State private var isNearBottom = true
    @State private var isUserInteracting = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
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
                            fileChanges: fileChanges,
                            isRunning: isRunning,
                            onOpenFileInIDE: onOpenFileInIDE,
                            onPreviewImage: onPreviewImage,
                            onEditMessage: onEditMessage,
                            onRegenerateLast: onRegenerateLast,
                            onDeleteTurn: onDeleteTurn
                        )
                    }

                    // Isolated leaf view observing high-frequency live streaming properties
                    LCAgentLiveStreamingSection(
                        isFollowingBottom: isFollowingBottom,
                        onAutoFollowTick: {
                            if isFollowingBottom {
                                scrollToBottom(proxy, animated: false)
                            }
                        }
                    )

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
                        .id("agent-transcript-bottom")
                }
                .padding(.horizontal, 14)
                .padding(.top, 6)
            }
            .defaultScrollAnchor(.bottom)
            .scrollEdgeEffectStyle(.hard, for: .top)
            .scrollDismissesKeyboard(.interactively)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                let distanceFromBottom = geometry.contentSize.height - (geometry.contentOffset.y + geometry.containerSize.height)
                return distanceFromBottom <= 48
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
                        scrollToBottom(proxy, animated: !reduceMotion)
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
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
            .safeAreaInset(edge: .bottom, spacing: 0) {
                composerContent()
            }
            .onChange(of: messages.count) { _, _ in
                if isFollowingBottom {
                    scrollToBottom(proxy, animated: !reduceMotion)
                }
            }
            .onChange(of: pendingQuestions.count) { _, count in
                if count > 0 {
                    isFollowingBottom = true
                    scrollToBottom(proxy, animated: !reduceMotion)
                }
            }
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo("agent-transcript-bottom", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("agent-transcript-bottom", anchor: .bottom)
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
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(manager.phaseText.isEmpty ? "Working…" : manager.phaseText)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                                Text("\(LCAgentDisplayHelpers.formatElapsed(from: startedAt, to: context.date)) · Turn \(turnIndex)/\(maxTurns)")
                                    .font(.caption2.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }

                        if !manager.detailText.isEmpty {
                            Text(manager.detailText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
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
                            Text("Add credentials for Anthropic, OpenAI, Gemini, AWS Bedrock, Azure OpenAI, xAI, Groq, Mistral, DeepSeek, or OpenRouter—or connect a local Ollama / LM Studio endpoint.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Button(action: onOpenSettings) {
                        Label("Open Provider Settings", systemImage: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(14)
                .background {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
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
                                .fill(Color(.secondarySystemGroupedBackground))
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
    let fileChanges: [LCAgentFileChangeSummary]
    let isRunning: Bool
    let onOpenFileInIDE: ((String) -> Void)?
    let onPreviewImage: (UIImage, String?) -> Void
    let onEditMessage: (UUID, String) -> Void
    let onRegenerateLast: () -> Void
    let onDeleteTurn: (UUID) -> Void

    var body: some View {
        let resultsByCallID = buildToolResultLookup()
        let pairedToolUseIDs = buildPairedToolUseIDs()
        let visibleMessages = filterVisibleMessages(pairedToolUseIDs: pairedToolUseIDs)
        let lastAssistantID = visibleMessages.last(where: { $0.role == .assistant })?.id

        ForEach(visibleMessages) { message in
            LCAgentMessageRow(
                message: message,
                toolResultsByCallID: resultsByCallID,
                pairedToolUseIDs: pairedToolUseIDs,
                isLatestAssistant: message.id == lastAssistantID,
                isRunning: isRunning,
                onPreviewImage: onPreviewImage,
                onEditMessage: onEditMessage,
                onRegenerateLast: onRegenerateLast,
                onDeleteTurn: onDeleteTurn
            )
        }

        if !fileChanges.isEmpty {
            LCAgentFileChangesSection(
                changes: fileChanges,
                onOpenFileInIDE: onOpenFileInIDE
            )
        }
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

// MARK: - Message Row (Unary Container for LazyVStack Fast Path)

private struct LCAgentMessageRow: View {
    let message: LCAgentMessage
    let toolResultsByCallID: [String: LCAgentToolResultPayload]
    let pairedToolUseIDs: Set<String>
    let isLatestAssistant: Bool
    let isRunning: Bool
    let onPreviewImage: (UIImage, String?) -> Void
    let onEditMessage: (UUID, String) -> Void
    let onRegenerateLast: () -> Void
    let onDeleteTurn: (UUID) -> Void

    var body: some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 8) {
            switch message.role {
            case .user:
                LCAgentUserBubble(
                    messageID: message.id,
                    displayText: message.displayText.trimmingCharacters(in: .whitespacesAndNewlines),
                    attachedContextLabels: message.attachedContextLabels ?? [],
                    imageBlocks: indexedImages(from: message.imageBlocks),
                    createdAt: message.createdAt,
                    onPreviewImage: onPreviewImage,
                    onEdit: {
                        onEditMessage(message.id, message.displayText)
                    },
                    onDelete: {
                        onDeleteTurn(message.id)
                    }
                )
            case .assistant:
                LCAgentAssistantMessageBody(
                    messageID: message.id,
                    blocks: message.blocks,
                    plainText: message.plainText,
                    createdAt: message.createdAt,
                    usage: message.usage,
                    toolResultsByCallID: toolResultsByCallID,
                    isLatestAssistant: isLatestAssistant,
                    isRunning: isRunning,
                    onPreviewImage: onPreviewImage,
                    onRegenerateLast: onRegenerateLast,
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
                        durationSeconds: nil
                    )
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
    let messageID: UUID
    let displayText: String
    let attachedContextLabels: [String]
    let imageBlocks: [LCAgentImageBlockItem]
    let createdAt: Date
    let onPreviewImage: (UIImage, String?) -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if !attachedContextLabels.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(attachedContextLabels, id: \.self) { label in
                            LCAgentBadgePill(label, systemImage: "paperclip", tint: .accentColor)
                        }
                    }
                }
                .frame(maxWidth: 320, alignment: .trailing)
            }

            if !imageBlocks.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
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
                .frame(maxWidth: 320, alignment: .trailing)
            }

            if !displayText.isEmpty {
                Text(displayText)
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
            }

            Text(LCAgentDisplayHelpers.formatTimeOnly(createdAt))
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .padding(.trailing, 4)
        }
        .contextMenu {
            if !displayText.isEmpty {
                Button("Copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = displayText
                }
                Button("Edit & Resend", systemImage: "pencil", action: onEdit)
            }
            Button("Delete Turn", systemImage: "trash", role: .destructive, action: onDelete)
        }
    }
}

// MARK: - Assistant Message Body

private struct LCAgentAssistantMessageBody: View {
    let messageID: UUID
    let blocks: [LCAgentContentBlock]
    let plainText: String
    let createdAt: Date
    let usage: LCAgentTokenUsage?
    let toolResultsByCallID: [String: LCAgentToolResultPayload]
    let isLatestAssistant: Bool
    let isRunning: Bool
    let onPreviewImage: (UIImage, String?) -> Void
    let onRegenerateLast: () -> Void
    let onDelete: () -> Void

    @State private var copyTick = 0
    @State private var copied = false

    private var indexedBlocks: [LCAgentIndexedBlock] {
        blocks.enumerated().map { index, block in
            let stableID: String
            switch block {
            case .toolUse(let call):
                stableID = "tool-\(call.id)"
            case .toolResult(let payload):
                stableID = "result-\(payload.toolUseId)"
            case .thinking:
                stableID = "thinking-\(messageID.uuidString)-\(index)"
            case .providerReasoning(let provider, _, _, _):
                stableID = "provider-reasoning-\(provider)-\(messageID.uuidString)-\(index)"
            case .text:
                stableID = "text-\(messageID.uuidString)-\(index)"
            case .image(let dataBase64, _, _):
                stableID = "image-\(index)-\(LCAgentImageCache.cacheKey(for: dataBase64))"
            }
            return LCAgentIndexedBlock(id: stableID, block: block)
        }
    }

    private var copyableText: String {
        plainText.trimmingCharacters(in: .whitespacesAndNewlines)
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
                    LCAgentToolCallCard(
                        toolName: call.name,
                        summary: toolCallSummary(call: call, result: result),
                        argumentsText: call.inputJSON,
                        outputText: result?.content,
                        isRunning: result == nil,
                        isError: result?.isError ?? false,
                        durationSeconds: nil
                    )
                    if let base64 = result?.imageBase64, !base64.isEmpty {
                        LCAgentCachedBase64ImageView(
                            base64: base64,
                            caption: "\(call.name) output",
                            contentMode: .fit,
                            maxHeight: 240,
                            cornerRadius: 14,
                            onTap: { uiImage in
                                onPreviewImage(uiImage, "\(call.name) screenshot")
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
                            onTap: { uiImage in
                                onPreviewImage(uiImage, caption)
                            }
                        )
                    }
                }
            }

            // Timestamp, token usage, and compact action bar
            HStack(spacing: 4) {
                HStack(spacing: 6) {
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

                Spacer(minLength: 4)

                if !copyableText.isEmpty {
                    Button {
                        UIPasteboard.general.string = copyableText
                        copyTick += 1
                        copied = true
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                            .frame(minWidth: 44, minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .sensoryFeedback(.success, trigger: copyTick)
                    .accessibilityLabel(copied ? "Response copied" : "Copy response")
                }

                if isLatestAssistant && !isRunning {
                    Button(action: onRegenerateLast) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 36)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Regenerate response")
                }
            }
        }
        .contextMenu {
            if !copyableText.isEmpty {
                Button("Copy Response", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = copyableText
                    copyTick += 1
                    copied = true
                }
            }
            if isLatestAssistant && !isRunning {
                Button("Regenerate Response", systemImage: "arrow.clockwise", action: onRegenerateLast)
            }
            Button("Delete Turn", systemImage: "trash", role: .destructive, action: onDelete)
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copied = false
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
        LCAgentMarkdownView(text: text)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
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
                            .fill(Color(.secondarySystemGroupedBackground))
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

// MARK: - Floating Liquid Glass Multimodal Composer

private struct LCAgentComposerBar: View {
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    let attachments: [LCAgentComposerAttachment]
    let imageAttachments: [LCAgentImageAttachment]
    let queuedSteers: [LCAgentQueuedSteer]
    let isRunning: Bool
    let isCapturingScreenshot: Bool
    let supportsVision: Bool
    let composerNotice: String?
    let hasActiveDebugApp: Bool
    let activeDebugAppName: String?
    let activeProject: LCStudioProjectInfo?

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
    let onSend: () -> Void
    let onCancel: () -> Void

    private var hasText: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSend: Bool {
        hasText || !imageAttachments.isEmpty
    }

    var body: some View {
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
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button(action: onDismissNotice) {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 32, minHeight: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss notice")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 12)
            }

            if !queuedSteers.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(queuedSteers) { steer in
                            LCAgentQueuedSteerChip(text: steer.text) {
                                onRemoveQueuedSteer(steer.id)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }

            if !imageAttachments.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ScrollView(.horizontal, showsIndicators: false) {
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
                                            .frame(minWidth: 32, minHeight: 32)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .offset(x: 8, y: -8)
                                    .accessibilityLabel("Remove attached image")
                                }
                                .padding(.top, 6)
                                .padding(.trailing, 4)
                            }
                        }
                        .padding(.horizontal, 14)
                    }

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
                                    .font(.caption)
                                    .frame(minWidth: 28, minHeight: 28)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(attachment.label) context")
                        }
                        .foregroundStyle(.tint)
                        .padding(.leading, 10)
                        .padding(.trailing, 4)
                        .frame(minHeight: 32)
                        .background {
                            Capsule()
                                .fill(Color.accentColor.opacity(0.14))
                        }
                    }
                }
                .padding(.horizontal, 14)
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

                    if UIPasteboard.general.hasImages {
                        Button {
                            onPasteClipboardImage()
                        } label: {
                            Label("Paste Image from Clipboard", systemImage: "doc.on.clipboard")
                        }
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
                    if canSend {
                        onSend()
                    }
                }
                .padding(.vertical, 10)

                if isRunning {
                    if canSend {
                        Button(action: onSend) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.subheadline.weight(.bold))
                                .frame(width: 36, height: 36)
                        }
                        .buttonStyle(.glassProminent)
                        .clipShape(Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .accessibilityLabel("Queue Steering Message")
                    }

                    Button(action: onCancel) {
                        Image(systemName: "stop.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 36)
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
                            .font(.subheadline.weight(.bold))
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.glassProminent)
                    .clipShape(Circle())
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(!canSend)
                    .accessibilityLabel("Send Message")
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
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
            .frame(minHeight: 32)
            .background {
                Capsule()
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color(.secondarySystemGroupedBackground))
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        isSelected ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08),
                        lineWidth: 0.75
                    )
            }
            .contentShape(Capsule())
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
