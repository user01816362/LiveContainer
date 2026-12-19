//
//  LCAgentFloatingOverlayView.swift
//  LiveContainerSwiftUI
//
//  Three-state progressive Liquid Glass floating AI Agent overlay:
//    1. Collapsed Pill (top-center safe area, draggable, clear of Multitask Dock,
//       live phase text, quick voice dictation, quick stop, amber pulse on ask_user)
//    2. Expanded Half Card (~50% bottom Liquid Glass card leaving top guest app live)
//    3. Expanded Tall Card (~84% Liquid Glass card) + on-demand [Inspect] sheet
//

import SwiftUI
import UIKit

struct LCAgentFloatingOverlayView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    private let overlayManager = LCAgentOverlayManager.shared
    private let agentManager = LCAgentSessionManager.shared
    private let voiceController = LCAgentVoiceInputController.shared

    private static let pillVoiceOwnerID = "floating_pill"

    // Draggable pill offset relative to its default top-center anchor
    @State private var pillOffset: CGSize = .zero
    @GestureState private var pillDragTranslation: CGSize = .zero
    @State private var pillSize: CGSize = CGSize(width: 220, height: 42)
    @State private var lastPillDragEndedAt: Date = .distantPast

    // Card height drag feedback
    @GestureState private var cardDragOffsetY: CGFloat = 0

    // Pill quick-voice session tracking
    @State private var isPillVoiceSessionActive = false
    @State private var pillVoiceTranscript = ""
    @State private var pillVoiceError: String?

    // Amber pulse animation when agent has pending ask_user questions
    @State private var questionPulse = false

    // Debug inspector sheet bound to the single shared activeDebugManager
    @State private var showInspectorSheet = false

    private var activeDebugManager: LCDebugStudioManager? {
        sharedModel.activeDebugManager ?? DataManager.shared.model.activeDebugManager
    }

    private var status: LCAgentStatusSummary {
        agentManager.statusSummary
    }

    private var isPillVoiceOwned: Bool {
        voiceController.activeOwnerID == Self.pillVoiceOwnerID
    }

    private var isPillVoiceActive: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && voiceController.isActive
    }

    private var isPillVoiceRecording: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && voiceController.isRecording
    }

    private var isPillVoiceStarting: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && voiceController.isStarting
    }

    private var isPillVoiceFinishing: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && voiceController.isFinishing
    }

    private var isDraggingPill: Bool {
        pillDragTranslation != .zero
    }

    private var hasVisibleGuestTopBar: Bool {
        for app in MultitaskDockManager.shared.apps {
            guard let view = app.view, !view.isHidden, view.alpha >= 0.1 else { continue }
            if let vc = view._viewDelegate() as? DecoratedAppSceneViewController,
               !vc.isMinimized,
               let navBar = vc.navigationBar,
               !navBar.isHidden,
               navBar.alpha > 0.05 {
                return true
            }
        }
        return false
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                if overlayManager.isExpanded {
                    expandedFloatingCard(in: geo)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    collapsedPillContainer(in: geo)
                        .transition(.scale(scale: 0.92, anchor: .top).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.spring(response: 0.32, dampingFraction: 0.84), value: overlayManager.isExpanded)
            .animation(.spring(response: 0.30, dampingFraction: 0.86), value: overlayManager.isFullHeightCard)
        }
        .ignoresSafeArea(.container, edges: .all)
        .onChange(of: voiceController.errorMessage) { _, newError in
            if let newError, !newError.isEmpty {
                if isPillVoiceSessionActive {
                    isPillVoiceSessionActive = false
                    pillVoiceTranscript = ""
                }
                if !overlayManager.isExpanded {
                    pillVoiceError = newError
                }
            }
        }
        .task(id: pillVoiceError) {
            guard pillVoiceError != nil else { return }
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            pillVoiceError = nil
            voiceController.clearError()
        }
        .onChange(of: voiceController.isActive) { _, active in
            if !active && isPillVoiceSessionActive {
                isPillVoiceSessionActive = false
            }
        }
        .onChange(of: status.hasPendingQuestions) { _, hasPending in
            if hasPending {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    questionPulse = true
                }
            } else {
                withAnimation(.default) {
                    questionPulse = false
                }
            }
        }
        .onAppear {
            if status.hasPendingQuestions {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    questionPulse = true
                }
            }
        }
        .sheet(isPresented: $showInspectorSheet, onDismiss: {
            if !overlayManager.isExpanded {
                overlayManager.releaseKeyWindowToPrimaryHost()
            }
        }) {
            if let debugManager = activeDebugManager {
                LCAgentOverlayInspectorSheet(
                    appName: resolvedAppName,
                    manager: debugManager
                )
            } else {
                ContentUnavailableView(
                    "Debug Agent Unavailable",
                    systemImage: "waveform.path.ecg",
                    description: Text("Launch the app with Debug Agent attached to inspect logs, network traffic, view hierarchy, and runtime state.")
                )
            }
        }
    }

    // MARK: - State 1: Collapsed Pill

    private func collapsedPillContainer(in geo: GeometryProxy) -> some View {
        let safeTop = geo.safeAreaInsets.top
        let safeBottom = geo.safeAreaInsets.bottom
        let containerWidth = geo.size.width
        let containerHeight = geo.size.height

        let halfPillHeight = max(pillSize.height * 0.5, 20)
        let hasTopBar = hasVisibleGuestTopBar
        let defaultTopY: CGFloat = hasTopBar ? (safeTop + 56) : (safeTop + 14)

        let baseX = containerWidth * 0.5
        let baseY = defaultTopY + halfPillHeight

        let horizontalEdgeClearance: CGFloat = 58
        let halfPillWidth = max(pillSize.width * 0.5, 92)
        let minX = min(baseX, horizontalEdgeClearance + halfPillWidth)
        let maxX = max(baseX, containerWidth - horizontalEdgeClearance - halfPillWidth)

        let minY = safeTop + 12 + halfPillHeight
        let maxY = max(minY, containerHeight - safeBottom - max(32, halfPillHeight + 12))

        let rawX = baseX + pillOffset.width + pillDragTranslation.width
        let rawY = baseY + pillOffset.height + pillDragTranslation.height
        let clampedX = min(max(rawX, minX), maxX)
        let clampedY = min(max(rawY, minY), maxY)

        return collapsedPillContent
            .simultaneousGesture(
                DragGesture(minimumDistance: 6)
                    .updating($pillDragTranslation) { value, state, _ in
                        state = value.translation
                    }
                    .onEnded { value in
                        let dragDistance = hypot(value.translation.width, value.translation.height)
                        if dragDistance >= 6 {
                            lastPillDragEndedAt = Date()
                        }
                        let finalRawX = baseX + pillOffset.width + value.translation.width
                        let finalRawY = baseY + pillOffset.height + value.translation.height
                        let finalClampedX = min(max(finalRawX, minX), maxX)
                        let finalClampedY = min(max(finalRawY, minY), maxY)
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                            pillOffset = CGSize(
                                width: finalClampedX - baseX,
                                height: finalClampedY - baseY
                            )
                        }
                    }
            )
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                pillSize = frame.size
                if !overlayManager.isExpanded {
                    overlayManager.updateInteractiveFrame(frame)
                }
            }
            .position(x: clampedX, y: clampedY)
    }

    private var collapsedPillContent: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    guard !isDraggingPill && Date().timeIntervalSince(lastPillDragEndedAt) > 0.2 else {
                        return
                    }
                    if isPillVoiceSessionActive || isPillVoiceOwned {
                        let partial = pillVoiceTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                        voiceController.cancel(ownerID: Self.pillVoiceOwnerID)
                        isPillVoiceSessionActive = false
                        pillVoiceTranscript = ""
                        if !partial.isEmpty {
                            overlayManager.pendingComposerDraft = partial
                        }
                    }
                    pillVoiceError = nil
                    overlayManager.setExpanded(true)
                } label: {
                    HStack(spacing: 7) {
                        pillStatusIndicator

                        VStack(alignment: .leading, spacing: 1) {
                            Text(pillPrimaryLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if let subtitle = pillSecondaryLabel {
                                Text(subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(pillSubtitleColor)
                                    .lineLimit(pillSubtitleAllowsTwoLines ? 2 : 1)
                                    .contentTransition(.opacity)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand LiveContainer AI Agent")

                // Quick Voice Dictation button (dictate & auto-send/steer right from the pill)
                Button {
                    togglePillVoiceDictation()
                } label: {
                    Group {
                        if isPillVoiceStarting || isPillVoiceFinishing {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(.white)
                        } else {
                            Image(systemName: isPillVoiceRecording ? "waveform" : "mic.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(isPillVoiceRecording ? .white : .primary)
                        }
                    }
                    .frame(width: 28, height: 28)
                    .background(
                        isPillVoiceActive
                            ? AnyShapeStyle(Color.red)
                            : AnyShapeStyle(Color.primary.opacity(0.08)),
                        in: Circle()
                    )
                }
                .buttonStyle(.plain)
                .disabled(isPillVoiceFinishing)
                .accessibilityLabel(isPillVoiceActive ? "Stop Voice Dictation and Send" : "Quick Voice Command")

                // Quick Stop button while Agent is actively running, or Close Float when pinned idle
                if status.isRunning {
                    Button {
                        agentManager.cancelRun()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.red.opacity(0.9), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop Agent Run")
                } else if overlayManager.isUserPinnedFloating {
                    Button {
                        overlayManager.exitFloatingMode()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close Floating Mode")
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: 304)
            .glassEffect(.regular, in: .capsule)
            .contextMenu {
                Button("Expand Chat", systemImage: "arrow.up.left.and.arrow.down.right") {
                    overlayManager.setExpanded(true)
                }
                Button("Open Full Chat", systemImage: "macwindow") {
                    overlayManager.openFullStudio()
                }
                Button("Open Builder", systemImage: "hammer") {
                    sharedModel.openBuilder(tab: sharedModel.activeBuilderTab)
                }
                Button("Open Linux CLI", systemImage: "terminal") {
                    sharedModel.openLinuxWorkspace(tab: sharedModel.activeLinuxTab)
                }
                Divider()
                Button("Close Floating Mode", systemImage: "xmark", role: .destructive) {
                    overlayManager.exitFloatingMode()
                }
            }
            .overlay {
                if status.hasPendingQuestions {
                    Capsule()
                        .strokeBorder(
                            Color.orange.opacity(questionPulse ? 0.95 : 0.35),
                            lineWidth: questionPulse ? 2.0 : 1.0
                        )
                        .allowsHitTesting(false)
                } else if isPillVoiceActive {
                    Capsule()
                        .strokeBorder(Color.red.opacity(0.85), lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
            .shadow(
                color: status.hasPendingQuestions
                    ? Color.orange.opacity(questionPulse ? 0.42 : 0.14)
                    : Color.black.opacity(0.18),
                radius: status.hasPendingQuestions ? 12 : 8,
                y: 4
            )
        }
    }

    @ViewBuilder
    private var pillStatusIndicator: some View {
        if isPillVoiceActive {
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
        } else if status.hasPendingQuestions {
            Circle()
                .fill(Color.orange)
                .frame(width: 8, height: 8)
                .scaleEffect(questionPulse ? 1.25 : 0.85)
        } else if status.isRunning {
            ProgressView()
                .controlSize(.mini)
                .tint(.accentColor)
        } else {
            Image(systemName: "sparkles")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
        }
    }

    private var pillPrimaryLabel: String {
        if isPillVoiceStarting {
            return "Starting Mic…"
        }
        if isPillVoiceFinishing {
            let live = pillVoiceTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            return live.isEmpty ? "Finishing…" : live
        }
        if isPillVoiceRecording {
            let live = pillVoiceTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
            return live.isEmpty ? "Listening…" : live
        }
        if status.hasPendingQuestions {
            return "Agent Needs Input"
        }
        if status.isRunning {
            return status.phaseText.isEmpty ? "Working…" : status.phaseText
        }
        return pillContextTitle
    }

    private var pillSecondaryLabel: String? {
        if isPillVoiceFinishing {
            return "Sending voice command…"
        }
        if isPillVoiceRecording {
            return "Tap mic to send"
        }
        if isPillVoiceStarting {
            return "Preparing voice input"
        }
        if let pillVoiceError, !pillVoiceError.isEmpty {
            return pillVoiceError
        }
        if status.hasPendingQuestions {
            if let prompt = agentManager.pendingQuestions.first?.prompt
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !prompt.isEmpty {
                return prompt
            }
            return "Tap to answer"
        }
        let liveSnippet = status.liveResponseSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
        if !liveSnippet.isEmpty {
            return liveSnippet
        }
        if status.isRunning {
            let detail = status.detailText.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? pillContextTitle : detail
        }
        let lastSnippet = status.lastAssistantSnippet.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lastSnippet.isEmpty {
            return lastSnippet
        }
        if let debugManager = activeDebugManager, debugManager.isConnected {
            return "Debug Live · Tap to chat"
        }
        return "Tap to chat"
    }

    private var pillSubtitleAllowsTwoLines: Bool {
        if isPillVoiceActive || pillVoiceError != nil {
            return false
        }
        if status.hasPendingQuestions {
            return true
        }
        if !status.liveResponseSnippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if !status.isRunning && !status.lastAssistantSnippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        return false
    }

    private var pillSubtitleColor: Color {
        if pillVoiceError != nil {
            return .red
        }
        if status.hasPendingQuestions {
            return .orange
        }
        return .secondary
    }

    // MARK: - States 2 & 3: Expanded Floating Card (50% / 84%)

    private func expandedFloatingCard(in geo: GeometryProxy) -> some View {
        let safeTop = geo.safeAreaInsets.top
        let safeBottom = geo.safeAreaInsets.bottom
        let totalHeight = geo.size.height
        let desiredHeight: CGFloat = overlayManager.isFullHeightCard
            ? max(420, totalHeight * 0.84)
            : max(320, totalHeight * 0.50)
        let maxAvailableHeight = max(180, totalHeight - safeTop - safeBottom - 16)
        let interactiveHeight = max(
            180,
            min(max(180, desiredHeight - cardDragOffsetY), maxAvailableHeight)
        )

        return VStack(spacing: 0) {
            // Grabber & Compact Liquid Glass Header
            VStack(spacing: 4) {
                Capsule()
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 40, height: 4.5)
                    .padding(.top, 8)
                    .padding(.bottom, 2)

                expandedCardHeader
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 10)
                    .updating($cardDragOffsetY) { value, state, _ in
                        state = value.translation.height
                    }
                    .onEnded { value in
                        let dy = value.predictedEndTranslation.height
                        if dy < -70 {
                            overlayManager.isFullHeightCard = true
                        } else if dy > 90 {
                            if overlayManager.isFullHeightCard {
                                overlayManager.isFullHeightCard = false
                            } else {
                                overlayManager.setExpanded(false)
                            }
                        }
                    }
            )

            Divider()
                .opacity(0.22)

            // Embedded Live Agent Chat in floatingOverlay presentation mode
            LCAgentChatView(
                onOpenFileInIDE: { filePath in
                    overlayManager.setExpanded(false)
                    sharedModel.openBuilder(
                        tab: .editor,
                        projectId: agentManager.activeProjectId,
                        filePath: filePath
                    )
                },
                onOpenDump: { _ in
                    overlayManager.setExpanded(false)
                    sharedModel.openStudio(section: .dumps)
                },
                presentationMode: .floatingOverlay
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity)
        .frame(height: interactiveHeight)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(
                    status.hasPendingQuestions
                        ? Color.orange.opacity(0.65)
                        : Color.white.opacity(0.18),
                    lineWidth: status.hasPendingQuestions ? 1.5 : 0.75
                )
                .allowsHitTesting(false)
        }
        .shadow(color: Color.black.opacity(0.28), radius: 22, y: 8)
        .padding(.horizontal, 8)
        .padding(.bottom, safeBottom + 6)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            if overlayManager.isExpanded {
                overlayManager.updateInteractiveFrame(frame)
            }
        }
    }

    private var expandedCardHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(headerStatusColor)
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1) {
                    Text(resolvedAppName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(headerSubtitle)
                        .font(.caption2)
                        .foregroundStyle(status.hasPendingQuestions ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if activeDebugManager != nil {
                Button {
                    overlayManager.acquireKeyWindowForInput()
                    showInspectorSheet = true
                } label: {
                    Label("Inspect", systemImage: "waveform.path.ecg")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
                .accessibilityLabel("Open Live Debug Inspector")
            }

            Button {
                overlayManager.isFullHeightCard.toggle()
            } label: {
                Image(systemName: overlayManager.isFullHeightCard
                      ? "arrow.down.right.and.arrow.up.left"
                      : "arrow.up.left.and.arrow.down.right")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .accessibilityLabel(overlayManager.isFullHeightCard ? "Shrink Chat Card" : "Expand Chat Card")

            Button {
                overlayManager.openFullStudio()
            } label: {
                if activeDebugManager != nil {
                    Image(systemName: "macwindow")
                        .font(.caption.weight(.semibold))
                } else {
                    Label("Full Chat", systemImage: "macwindow")
                        .font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .accessibilityLabel("Open Full Chat")

            Button {
                overlayManager.setExpanded(false)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .accessibilityLabel("Collapse Overlay to Pill")

            Button {
                overlayManager.exitFloatingMode()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .accessibilityLabel("Close Floating Agent")
        }
    }

    // MARK: - Helpers

    private var activeBuilderProjectName: String? {
        guard sharedModel.isBuilderPresented else { return nil }
        let targetId = sharedModel.builderRequestedProjectId ?? agentManager.activeProjectId
        if let targetId,
           let match = agentManager.projects.first(where: { $0.id == targetId }) {
            return match.name
        }
        return agentManager.projects.first?.name
    }

    private var pillContextTitle: String {
        if let name = overlayManager.appName, !name.isEmpty {
            return name
        }
        if let debugApp = sharedModel.activeDebugApp {
            return debugApp.displayName
        }
        if sharedModel.isLinuxWorkspacePresented {
            return LCLinuxWorkspaceManager.shared.activeContainer?.name ?? "Linux CLI"
        }
        if let builderProject = activeBuilderProjectName, !builderProject.isEmpty {
            return builderProject
        }
        return "AI Agent"
    }

    private var resolvedAppName: String {
        if let name = overlayManager.appName, !name.isEmpty {
            return name
        }
        if let debugApp = sharedModel.activeDebugApp {
            return debugApp.displayName
        }
        if sharedModel.isLinuxWorkspacePresented {
            return LCLinuxWorkspaceManager.shared.activeContainer?.name ?? "Linux CLI"
        }
        if let builderProject = activeBuilderProjectName, !builderProject.isEmpty {
            return builderProject
        }
        return "AI Agent"
    }

    private var headerStatusColor: Color {
        if status.hasPendingQuestions { return .orange }
        if status.isRunning { return .cyan }
        if activeDebugManager?.isConnected == true { return .green }
        return .secondary
    }

    private var headerSubtitle: String {
        if status.hasPendingQuestions {
            return "Waiting for your answer"
        }
        if status.isRunning {
            return status.detailText.isEmpty ? status.phaseText : "\(status.phaseText) · \(status.detailText)"
        }
        if let debugManager = activeDebugManager {
            if debugManager.isConnected {
                let pid = debugManager.telemetryStore.pid
                return pid > 0 ? "Debug Connected · PID \(pid)" : "Debug Connected"
            }
            if debugManager.isConnecting {
                return "Connecting Debug Agent…"
            }
        }
        if let pid = overlayManager.pid, pid > 0 {
            return "PID \(pid)"
        }
        return "Live Overlay"
    }

    private func togglePillVoiceDictation() {
        if isPillVoiceActive {
            voiceController.stop(ownerID: Self.pillVoiceOwnerID)
            return
        }
        pillVoiceTranscript = ""
        pillVoiceError = nil
        isPillVoiceSessionActive = true
        voiceController.clearError()
        voiceController.toggle(
            ownerID: Self.pillVoiceOwnerID,
            onTranscript: { spoken in
                pillVoiceTranscript = spoken
            },
            onComplete: { finalTranscript in
                finishPillVoiceCapture(with: finalTranscript)
            }
        )
    }

    private func finishPillVoiceCapture(with finalTranscript: String) {
        isPillVoiceSessionActive = false
        let transcript = (finalTranscript.isEmpty ? pillVoiceTranscript : finalTranscript)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        pillVoiceTranscript = ""
        guard !transcript.isEmpty else { return }
        agentManager.ensureLoaded()
        agentManager.sendPrompt(transcript)
    }
}

// MARK: - On-Demand Debug Inspector Sheet (Reusing LCDebugInspectorTrayView)

private struct LCAgentOverlayInspectorSheet: View {
    let appName: String
    let manager: LCDebugStudioManager

    @Environment(\.dismiss) private var dismiss
    @State private var selectedTab: LCDebugInspectorTab = .network
    @State private var drawerDetent: LCDebugDrawerDetent = .expanded
    @State private var toastMessage: String?

    var body: some View {
        @Bindable var networkStore = manager.networkStore
        @Bindable var inspectorStore = manager.inspectorStore

        NavigationStack {
            VStack(spacing: 8) {
                LCDebugTelemetryBar(
                    telemetryStore: manager.telemetryStore,
                    isConnected: manager.isConnected,
                    onCopyLANURL: { url in
                        copyWithFeedback(url, message: "Copied Mac LAN URL")
                    }
                )
                .padding(.horizontal, 12)

                quickActionsBar
                    .padding(.horizontal, 12)

                LCDebugInspectorTrayView(
                    manager: manager,
                    selectedTab: $selectedTab,
                    drawerDetent: $drawerDetent,
                    isSideSplit: true,
                    onSelectTab: { tab in
                        selectedTab = tab
                        triggerTabLoad(tab)
                    },
                    onCopyWithFeedback: copyWithFeedback,
                    onShowToast: showToast
                )
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(
                LinearGradient(
                    colors: [Color(red: 0.05, green: 0.08, blue: 0.14), Color(red: 0.02, green: 0.03, blue: 0.06)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()
            )
            .navigationTitle("\(appName) Inspector")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !manager.isConnected {
                        Button("Reconnect") {
                            manager.reconnect()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear {
            if manager.isConnected {
                triggerTabLoad(selectedTab)
            }
        }
        .sheet(item: $networkStore.selectedTransaction) { entry in
            LCDebugNetworkDetailSheet(entry: entry, manager: manager)
        }
        .sheet(item: $networkStore.replayTarget) { target in
            LCDebugNetworkReplaySheet(initialTarget: target, manager: manager)
        }
        .sheet(isPresented: $networkStore.showSettingsSheet) {
            LCDebugNetworkSettingsSheet(manager: manager)
        }
        .sheet(item: $inspectorStore.selectedClassDetail) { detail in
            ObjCClassInspectorSheet(detail: detail, onCopyWithFeedback: copyWithFeedback)
        }
        .sheet(item: $inspectorStore.inspectedViewSheetItem) { sv in
            LCDebugViewDetailSheet(info: sv, onCopy: copyWithFeedback)
        }
        .overlay(alignment: .top) {
            if let toastMessage {
                Text(toastMessage)
                    .font(.caption.bold())
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, 56)
                    .transition(.opacity)
            }
        }
        .task(id: toastMessage) {
            guard toastMessage != nil else { return }
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            withAnimation {
                toastMessage = nil
            }
        }
    }

    private var quickActionsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    Task { await manager.toggleXRay() }
                } label: {
                    Label("X-Ray", systemImage: "viewfinder")
                }
                .buttonStyle(.glassProminent)
                .tint(manager.telemetryStore.isXRayEnabled ? .orange : .secondary.opacity(0.35))

                Button {
                    Task { await manager.toggleTapInspect() }
                } label: {
                    Label("Tap Inspect", systemImage: "hand.tap.fill")
                }
                .buttonStyle(.glassProminent)
                .tint(manager.telemetryStore.isTapInspectEnabled ? .cyan : .secondary.opacity(0.35))

                Button {
                    Task { await manager.setNetworkPaused(!manager.telemetryStore.networkPaused) }
                } label: {
                    Label(
                        manager.telemetryStore.networkPaused ? "Net Paused" : "Net Capture",
                        systemImage: manager.telemetryStore.networkPaused ? "pause.circle.fill" : "dot.radiowaves.left.and.right"
                    )
                }
                .buttonStyle(.glassProminent)
                .tint(manager.telemetryStore.networkPaused ? .red : .teal.opacity(0.75))

                Button {
                    Task { await manager.simulateMemoryWarning() }
                } label: {
                    Label("MemWarn", systemImage: "memorychip")
                }
                .buttonStyle(.glass)
            }
            .font(.caption.weight(.semibold))
            .controlSize(.small)
        }
    }

    private func triggerTabLoad(_ tab: LCDebugInspectorTab) {
        Task {
            switch tab {
            case .events: await manager.loadEvents()
            case .hierarchy: await manager.loadHierarchy()
            case .runtime:
                await manager.loadDylibs()
                await manager.searchObjCClasses(query: "")
                await manager.loadFridaInfo()
            case .sandbox: await manager.loadSandbox()
            default: break
            }
        }
    }

    private func showToast(_ message: String) {
        withAnimation { toastMessage = message }
    }

    private func copyWithFeedback(_ value: String, message: String) {
        UIPasteboard.general.string = value
        showToast(message)
    }
}
