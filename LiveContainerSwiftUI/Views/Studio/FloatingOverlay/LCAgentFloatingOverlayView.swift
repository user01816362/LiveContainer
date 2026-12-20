//
//  LCAgentFloatingOverlayView.swift
//  LiveContainerSwiftUI
//
//  Three-mode Liquid Glass AI Agent overlay:
//    1. Minimized Pill (status-bar safe, jitter-free drag, tap-to-mute live
//       voice waveform, dedicated send/mic/expand/stop-or-dismiss zones)
//    2. Scalable Floating Window (draggable header, bottom-trailing corner
//       resize handle, persistent size & position across transitions)
//    3. True Full Screen (edge-to-edge opaque backdrop, safe-area padded
//       header and composer, instant toggle back to saved floating window)
//

import SwiftUI
import UIKit

struct LCAgentFloatingOverlayView: View {
    @Environment(\.appearsActive) var appearsActive
    @EnvironmentObject var sharedModel: SharedModel
    let overlayManager = LCAgentOverlayManager.shared
    let agentManager = LCAgentSessionManager.shared
    let voiceController = LCAgentVoiceInputController.shared

    static let pillVoiceOwnerID = "floating_pill"
    static let overlayCoordinateSpaceName = "agentOverlaySpace"

    // Draggable pill offset relative to its default top-center anchor
    @State var pillOffset: CGSize = .zero
    @GestureState var pillDragTranslation: CGSize = .zero
    @State var pillSize: CGSize = CGSize(width: 286, height: 56)
    @State var lastPillDragEndedAt: Date = .distantPast

    // Live floating window drag & resize deltas in overlay coordinate space
    @GestureState var floatingDragTranslation: CGSize = .zero
    @GestureState var floatingResizeDelta: CGSize = .zero

    // Pill quick-voice session tracking
    @State private var isPillVoiceSessionActive = false
    @State var pillVoiceTranscript = ""
    @State var pillVoiceError: String?

    // Amber pulse animation when agent has pending ask_user questions
    @State var questionPulse = false

    // Debug inspector & agent settings sheets
    @State var showInspectorSheet = false
    @State var showSettingsSheet = false

    var activeDebugManager: LCDebugStudioManager? {
        sharedModel.activeDebugManager ?? DataManager.shared.model.activeDebugManager
    }

    var status: LCAgentStatusSummary {
        agentManager.statusSummary
    }

    private var isPillVoiceOwned: Bool {
        voiceController.activeOwnerID == Self.pillVoiceOwnerID
    }

    var isPillVoiceActive: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && voiceController.isActive
    }

    var isPillVoiceRecording: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && (voiceController.isRecording || voiceController.isMuted)
    }

    var isPillVoiceStarting: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && voiceController.isStarting
    }

    var isPillVoiceFinishing: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && voiceController.isFinishing
    }

    var isPillVoiceInteractive: Bool {
        isPillVoiceRecording && !isPillVoiceStarting && !isPillVoiceFinishing
    }

    private var isDraggingPill: Bool {
        pillDragTranslation != .zero
    }

    var isResizingFloating: Bool {
        floatingResizeDelta != .zero
    }

    var hasVisibleGuestTopBar: Bool {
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
            let safeTop = max(geo.safeAreaInsets.top, overlayManager.windowSafeAreaInsets.top)
            let safeBottom = max(geo.safeAreaInsets.bottom, overlayManager.windowSafeAreaInsets.bottom)
            let safeLeading = max(geo.safeAreaInsets.leading, overlayManager.windowSafeAreaInsets.leading)
            let safeTrailing = max(geo.safeAreaInsets.trailing, overlayManager.windowSafeAreaInsets.trailing)

            ZStack {
                if overlayManager.mode == .fullscreen {
                    Color(uiColor: .systemBackground)
                        .ignoresSafeArea()
                }

                if overlayManager.mode == .minimized {
                    collapsedPillContainer(
                        in: geo,
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        safeLeading: safeLeading,
                        safeTrailing: safeTrailing
                    )
                    .transition(.scale(scale: 0.92, anchor: .top).combined(with: .opacity))
                } else {
                    expandedOverlayContainer(
                        in: geo,
                        safeTop: safeTop,
                        safeBottom: safeBottom,
                        safeLeading: safeLeading,
                        safeTrailing: safeTrailing
                    )
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(.named(Self.overlayCoordinateSpaceName))
            .animation(.spring(response: 0.30, dampingFraction: 0.86), value: overlayManager.mode)
        }
        .ignoresSafeArea(.container, edges: .all)
        .onChange(of: voiceController.errorMessage) { _, newError in
            if let newError, !newError.isEmpty {
                if isPillVoiceSessionActive {
                    isPillVoiceSessionActive = false
                    pillVoiceTranscript = ""
                }
                if overlayManager.mode == .minimized {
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
        .sheet(isPresented: $showSettingsSheet, onDismiss: {
            if !overlayManager.isExpanded {
                overlayManager.releaseKeyWindowToPrimaryHost()
            }
        }) {
            LCAgentSettingsView()
        }
    }

    // MARK: - Actions & Voice Helpers

    func handoffPillVoiceDraftIfNeeded() {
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
    }

    func expandPillToFloatingChat() {
        guard !isDraggingPill && Date().timeIntervalSince(lastPillDragEndedAt) > 0.18 else {
            return
        }
        handoffPillVoiceDraftIfNeeded()
        overlayManager.setMode(.floating)
    }

    func togglePillVoiceMute() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        voiceController.toggleMute(ownerID: Self.pillVoiceOwnerID)
    }

    func startPillVoiceDictation() {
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

    func closeFloatingModeCompletely() {
        if isPillVoiceSessionActive || isPillVoiceOwned {
            voiceController.cancel(ownerID: Self.pillVoiceOwnerID)
            isPillVoiceSessionActive = false
            pillVoiceTranscript = ""
        }
        overlayManager.exitFloatingMode()
        if agentManager.isIncognito {
            agentManager.exitIncognitoMode(restorePrevious: true)
        }
    }

    // MARK: - Context & Labels

    private var activeBuilderProjectName: String? {
        guard sharedModel.isBuilderPresented else { return nil }
        let targetId = sharedModel.builderRequestedProjectId ?? agentManager.activeProjectId
        if let targetId,
           let match = agentManager.projects.first(where: { $0.id == targetId }) {
            return match.name
        }
        return agentManager.projects.first?.name
    }

    var pillContextTitle: String {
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
        pillContextTitle
    }

    var headerStatusColor: Color {
        if status.hasPendingQuestions { return .orange }
        if status.isRunning { return .cyan }
        if activeDebugManager?.isConnected == true { return .green }
        return .secondary
    }

    var compactHeaderSubtitle: String {
        if activeDebugManager != nil {
            return "Debug Live"
        }
        return overlayManager.mode == .fullscreen ? "Full Screen" : "Floating"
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
        .lcToast(message: $toastMessage)
    }

    private var quickActionsBar: some View {
        ScrollView(.horizontal) {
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
        .scrollIndicators(.hidden)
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
        toastMessage = message
    }

    private func copyWithFeedback(_ value: String, message: String) {
        UIPasteboard.general.string = value
        showToast(message)
    }
}
