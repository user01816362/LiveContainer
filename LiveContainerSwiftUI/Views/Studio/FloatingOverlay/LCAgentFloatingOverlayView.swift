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

    // Draggable pill offset relative to its default top-center anchor
    @State private var pillOffset: CGSize = .zero
    @GestureState private var pillDragTranslation: CGSize = .zero
    @State private var pillSize: CGSize = CGSize(width: 220, height: 42)

    // Card height drag feedback
    @GestureState private var cardDragOffsetY: CGFloat = 0

    // Pill quick-voice session tracking
    @State private var isPillVoiceSessionActive = false
    @State private var pillVoiceDraft = ""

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
        .onChange(of: voiceController.isRecording) { wasRecording, isRecording in
            if wasRecording && !isRecording && isPillVoiceSessionActive {
                finishPillVoiceCapture()
            }
        }
        .onChange(of: status.hasPendingQuestions) { _, hasPending in
            if hasPending {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    questionPulse = true
                }
            } else {
                questionPulse = false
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

        let baseX = containerWidth * 0.5
        let baseY = safeTop + 28

        let horizontalEdgeClearance: CGFloat = 58
        let halfPillWidth = max(pillSize.width * 0.5, 92)
        let minX = min(baseX, horizontalEdgeClearance + halfPillWidth)
        let maxX = max(baseX, containerWidth - horizontalEdgeClearance - halfPillWidth)

        let minY = safeTop + 26
        let maxY = max(minY, containerHeight - safeBottom - 36)

        let rawX = baseX + pillOffset.width + pillDragTranslation.width
        let rawY = baseY + pillOffset.height + pillDragTranslation.height
        let clampedX = min(max(rawX, minX), maxX)
        let clampedY = min(max(rawY, minY), maxY)

        return collapsedPillContent
            .onGeometryChange(for: CGRect.self) { proxy in
                proxy.frame(in: .global)
            } action: { frame in
                pillSize = frame.size
                if !overlayManager.isExpanded {
                    overlayManager.updateInteractiveFrame(frame)
                }
            }
            .position(x: clampedX, y: clampedY)
            .highPriorityGesture(
                DragGesture(minimumDistance: 6)
                    .updating($pillDragTranslation) { value, state, _ in
                        state = value.translation
                    }
                    .onEnded { value in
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
    }

    private var collapsedPillContent: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    if isPillVoiceSessionActive && voiceController.isRecording {
                        voiceController.stop()
                    }
                    overlayManager.setExpanded(true)
                } label: {
                    HStack(spacing: 7) {
                        pillStatusIndicator

                        VStack(alignment: .leading, spacing: 0) {
                            Text(pillPrimaryLabel)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if let subtitle = pillSecondaryLabel {
                                Text(subtitle)
                                    .font(.caption2)
                                    .foregroundStyle(status.hasPendingQuestions ? Color.orange : Color.secondary)
                                    .lineLimit(1)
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
                    Image(systemName: (isPillVoiceSessionActive && voiceController.isRecording) ? "waveform" : "mic.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle((isPillVoiceSessionActive && voiceController.isRecording) ? .white : .primary)
                        .frame(width: 28, height: 28)
                        .background(
                            (isPillVoiceSessionActive && voiceController.isRecording)
                                ? AnyShapeStyle(Color.red)
                                : AnyShapeStyle(Color.primary.opacity(0.08)),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel((isPillVoiceSessionActive && voiceController.isRecording) ? "Stop Voice Dictation and Send" : "Quick Voice Command")

                // Quick Stop button while Agent is actively running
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
                }
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: 290)
            .glassEffect(.regular.interactive(), in: .capsule)
            .overlay {
                if status.hasPendingQuestions {
                    Capsule()
                        .strokeBorder(
                            Color.orange.opacity(questionPulse ? 0.95 : 0.35),
                            lineWidth: questionPulse ? 2.0 : 1.0
                        )
                        .allowsHitTesting(false)
                } else if isPillVoiceSessionActive && voiceController.isRecording {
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
        if isPillVoiceSessionActive && voiceController.isRecording {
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
        if isPillVoiceSessionActive && voiceController.isRecording {
            let live = pillVoiceDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            return live.isEmpty ? "Listening…" : live
        }
        if status.hasPendingQuestions {
            return "Agent Needs Input"
        }
        if status.isRunning {
            return status.phaseText.isEmpty ? "Working…" : status.phaseText
        }
        return resolvedAppName
    }

    private var pillSecondaryLabel: String? {
        if isPillVoiceSessionActive && voiceController.isRecording {
            return "Tap mic to send"
        }
        if status.hasPendingQuestions {
            return "Tap to answer"
        }
        if status.isRunning {
            let detail = status.detailText.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? resolvedAppName : detail
        }
        if let debugManager = activeDebugManager, debugManager.isConnected {
            return "Debug Live · Tap to chat"
        }
        return "AI Agent"
    }

    // MARK: - States 2 & 3: Expanded Floating Card (50% / 84%)

    private func expandedFloatingCard(in geo: GeometryProxy) -> some View {
        let totalHeight = geo.size.height
        let baseCardHeight: CGFloat = overlayManager.isFullHeightCard
            ? max(420, totalHeight * 0.84)
            : max(320, totalHeight * 0.50)
        let interactiveHeight = min(
            max(240, baseCardHeight - cardDragOffsetY),
            totalHeight - geo.safeAreaInsets.top - 12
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
            LCAgentChatView(presentationMode: .floatingOverlay)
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
        .padding(.bottom, max(6, geo.safeAreaInsets.bottom > 0 ? 4 : 8))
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
                Label("Studio", systemImage: "macwindow")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .accessibilityLabel("Open Full Studio")

            Button {
                overlayManager.setExpanded(false)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
            }
            .buttonStyle(.glass)
            .controlSize(.small)
            .accessibilityLabel("Collapse Overlay to Pill")
        }
    }

    // MARK: - Helpers

    private var resolvedAppName: String {
        if let name = overlayManager.appName, !name.isEmpty {
            return name
        }
        if let debugApp = sharedModel.activeDebugApp {
            return debugApp.displayName
        }
        return "LiveContainer Agent"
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
        if isPillVoiceSessionActive && voiceController.isRecording {
            voiceController.stop()
            return
        }
        if voiceController.isRecording {
            voiceController.stop()
        }
        pillVoiceDraft = ""
        isPillVoiceSessionActive = true
        voiceController.clearError()
        voiceController.toggle { spoken in
            pillVoiceDraft = spoken
        }
    }

    private func finishPillVoiceCapture() {
        isPillVoiceSessionActive = false
        let transcript = pillVoiceDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        pillVoiceDraft = ""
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
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation {
                if toastMessage == message {
                    toastMessage = nil
                }
            }
        }
    }

    private func copyWithFeedback(_ value: String, message: String) {
        UIPasteboard.general.string = value
        showToast(message)
    }
}
