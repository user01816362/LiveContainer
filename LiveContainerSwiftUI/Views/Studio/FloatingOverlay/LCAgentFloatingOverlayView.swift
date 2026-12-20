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
    @Environment(\.appearsActive) private var appearsActive
    @EnvironmentObject private var sharedModel: SharedModel
    private let overlayManager = LCAgentOverlayManager.shared
    private let agentManager = LCAgentSessionManager.shared
    private let voiceController = LCAgentVoiceInputController.shared

    private static let pillVoiceOwnerID = "floating_pill"
    private static let overlayCoordinateSpaceName = "agentOverlaySpace"

    // Draggable pill offset relative to its default top-center anchor
    @State private var pillOffset: CGSize = .zero
    @GestureState private var pillDragTranslation: CGSize = .zero
    @State private var pillSize: CGSize = CGSize(width: 286, height: 56)
    @State private var lastPillDragEndedAt: Date = .distantPast

    // Live floating window drag & resize deltas in overlay coordinate space
    @GestureState private var floatingDragTranslation: CGSize = .zero
    @GestureState private var floatingResizeDelta: CGSize = .zero

    // Pill quick-voice session tracking
    @State private var isPillVoiceSessionActive = false
    @State private var pillVoiceTranscript = ""
    @State private var pillVoiceError: String?

    // Amber pulse animation when agent has pending ask_user questions
    @State private var questionPulse = false

    // Debug inspector & agent settings sheets
    @State private var showInspectorSheet = false
    @State private var showSettingsSheet = false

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
        isPillVoiceSessionActive && isPillVoiceOwned && (voiceController.isRecording || voiceController.isMuted)
    }

    private var isPillVoiceStarting: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && voiceController.isStarting
    }

    private var isPillVoiceFinishing: Bool {
        isPillVoiceSessionActive && isPillVoiceOwned && voiceController.isFinishing
    }

    private var isPillVoiceInteractive: Bool {
        isPillVoiceRecording && !isPillVoiceStarting && !isPillVoiceFinishing
    }

    private var isDraggingPill: Bool {
        pillDragTranslation != .zero
    }

    private var isResizingFloating: Bool {
        floatingResizeDelta != .zero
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

    // MARK: - Mode 1: Minimized Pill

    private func collapsedPillContainer(
        in geo: GeometryProxy,
        safeTop: CGFloat,
        safeBottom: CGFloat,
        safeLeading: CGFloat,
        safeTrailing: CGFloat
    ) -> some View {
        let containerWidth = geo.size.width
        let containerHeight = geo.size.height
        let availableWidth = max(240, containerWidth - safeLeading - safeTrailing - 20)
        let maxPillWidth = min(availableWidth, 368)

        let halfPillWidth = min(max(pillSize.width * 0.5, 134), availableWidth * 0.5)
        let halfPillHeight = max(pillSize.height * 0.5, 28)

        let hasTopBar = hasVisibleGuestTopBar
        let defaultTopY: CGFloat = hasTopBar ? (safeTop + 56) : (safeTop + 10)

        let baseX = safeLeading + (containerWidth - safeLeading - safeTrailing) * 0.5
        let baseY = defaultTopY + halfPillHeight

        let minX = min(baseX, safeLeading + 10 + halfPillWidth)
        let maxX = max(baseX, containerWidth - safeTrailing - 10 - halfPillWidth)
        let minY = safeTop + 10 + halfPillHeight
        let maxY = max(minY, containerHeight - safeBottom - 10 - halfPillHeight)

        let rawX = baseX + pillOffset.width + pillDragTranslation.width
        let rawY = baseY + pillOffset.height + pillDragTranslation.height
        let clampedX = min(max(rawX, minX), maxX)
        let clampedY = min(max(rawY, minY), maxY)

        return collapsedPillContent(maxWidth: maxPillWidth)
            .highPriorityGesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .named(Self.overlayCoordinateSpaceName))
                    .updating($pillDragTranslation) { value, state, _ in
                        state = value.translation
                    }
                    .onEnded { value in
                        let dragDistance = hypot(value.translation.width, value.translation.height)
                        if dragDistance >= 8 {
                            lastPillDragEndedAt = Date()
                        }
                        let projectedDX = value.translation.width
                            + (value.predictedEndTranslation.width - value.translation.width) * 0.35
                        let projectedDY = value.translation.height
                            + (value.predictedEndTranslation.height - value.translation.height) * 0.35
                        let finalRawX = baseX + pillOffset.width + projectedDX
                        let finalRawY = baseY + pillOffset.height + projectedDY
                        let finalClampedX = min(max(finalRawX, minX), maxX)
                        let finalClampedY = min(max(finalRawY, minY), maxY)
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) {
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
                if frame.size.width > 0 && frame.size.height > 0 {
                    pillSize = frame.size
                }
                overlayManager.updateInteractiveFrame(frame, for: .minimized)
            }
            .position(x: clampedX, y: clampedY)
    }

    private func collapsedPillContent(maxWidth: CGFloat) -> some View {
        let shouldHugWidth = !isPillVoiceInteractive && !status.isRunning && pillSecondaryLabel == nil
        return GlassEffectContainer(spacing: 6) {
            HStack(spacing: 8) {
                // Zone 1: Leading Mute/Status + Center Transcript/Waveform (fills full middle width — zero dead margins!)
                if isPillVoiceInteractive {
                    Button {
                        togglePillVoiceMute()
                    } label: {
                        Image(systemName: voiceController.isMuted ? "mic.slash.fill" : "mic.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(voiceController.isMuted ? .secondary : .red)
                            .contentTransition(.symbolEffect(.replace))
                            .frame(width: 38, height: 38)
                            .background(
                                voiceController.isMuted
                                    ? Color.secondary.opacity(0.16)
                                    : Color.red.opacity(0.18),
                                in: Circle()
                            )
                            .overlay {
                                if !voiceController.isMuted {
                                    Circle()
                                        .stroke(Color.red.opacity(0.45), lineWidth: 1.5)
                                        .scaleEffect(1.0 + CGFloat(voiceController.audioLevel) * 0.22)
                                        .animation(.easeOut(duration: 0.08), value: voiceController.audioLevel)
                                }
                            }
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(voiceController.isMuted ? "Unmute Voice Input" : "Mute Voice Input")
                    .accessibilityHint("Tap to toggle microphone silence")

                    VStack(alignment: .leading, spacing: 3) {
                        Button {
                            expandPillToFloatingChat()
                        } label: {
                            Text(pillPrimaryLabel)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.head)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(agentManager.isIncognito ? "Expand Incognito AI Agent" : "Expand AI Agent Chat")

                        Button {
                            togglePillVoiceMute()
                        } label: {
                            LCAgentLiveVoiceWaveformView(
                                bands: voiceController.frequencyBands,
                                dominantHz: voiceController.dominantFrequencyHz,
                                tint: voiceController.isMuted ? .secondary : .red,
                                barWidth: 3.0,
                                barSpacing: 2.5,
                                maxBarHeight: 15,
                                minBarHeight: 3.5,
                                showHzLabel: true,
                                isMuted: voiceController.isMuted
                            )
                            .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(voiceController.isMuted ? "Unmute Voice Input" : "Mute Voice Input")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                } else {
                    Button {
                        expandPillToFloatingChat()
                    } label: {
                        HStack(spacing: 8) {
                            pillStatusIndicator

                            VStack(alignment: .leading, spacing: 1) {
                                Text(pillPrimaryLabel)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                if let subtitle = pillSecondaryLabel {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(pillSubtitleColor)
                                        .lineLimit(pillSubtitleAllowsTwoLines ? 2 : 1)
                                        .contentTransition(.opacity)
                                }
                            }
                        }
                        .frame(maxWidth: shouldHugWidth ? nil : .infinity, minHeight: 38, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .layoutPriority(1)
                    .accessibilityLabel(agentManager.isIncognito ? "Expand Incognito AI Agent" : "Expand AI Agent Chat")
                }

                // Trailing Action Cluster (flush-trailing, concentric 36pt controls)
                HStack(spacing: 6) {
                    // Zone 2: Voice Action (Send/Finish when active, Mic when idle)
                    if isPillVoiceActive {
                        Button {
                            voiceController.stop(ownerID: Self.pillVoiceOwnerID)
                        } label: {
                            Group {
                                if isPillVoiceStarting || isPillVoiceFinishing {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(.white)
                                } else {
                                    Image(systemName: "arrow.up")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.white)
                                }
                            }
                            .frame(width: 36, height: 36)
                            .background(Color.blue, in: Circle())
                            .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .disabled(isPillVoiceFinishing)
                        .accessibilityLabel("Finish and Send Voice Prompt")
                    } else {
                        Button {
                            startPillVoiceDictation()
                        } label: {
                            Image(systemName: "mic.fill")
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 36, height: 36)
                                .background(Color.primary.opacity(0.10), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Start Voice Command")
                    }

                    // Zone 3: Dedicated Expand-to-Chat button
                    Button {
                        expandPillToFloatingChat()
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                            .background(Color.primary.opacity(0.10), in: Circle())
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Expand to Floating Chat")

                    // Zone 4: Stop Agent / Cancel Voice / Dismiss Pill button
                    if status.isRunning {
                        Button {
                            agentManager.cancelRun()
                        } label: {
                            Image(systemName: "stop.fill")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.red.opacity(0.92), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Stop Agent Run")
                    } else if isPillVoiceActive {
                        Button {
                            voiceController.cancel(ownerID: Self.pillVoiceOwnerID)
                            pillVoiceTranscript = ""
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 36, height: 36)
                                .background(Color.primary.opacity(0.10), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Cancel Voice Input")
                    } else if overlayManager.isUserPinnedFloating {
                        Button {
                            closeFloatingModeCompletely()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 36, height: 36)
                                .background(Color.primary.opacity(0.10), in: Circle())
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dismiss Floating Pill")
                    }
                }
            }
            .padding(.leading, isPillVoiceInteractive ? 8 : 14)
            .padding(.trailing, 8)
            .padding(.vertical, 7)
            .frame(minWidth: shouldHugWidth ? nil : 240, maxWidth: maxWidth, minHeight: 52, alignment: .leading)
            .fixedSize(horizontal: shouldHugWidth, vertical: false)
            .glassEffect(.regular, in: .capsule)
            .sensoryFeedback(.selection, trigger: voiceController.isMuted)
            .contextMenu {
                Button("Floating Window", systemImage: "macwindow") {
                    expandPillToFloatingChat()
                }
                Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
                    handoffPillVoiceDraftIfNeeded()
                    overlayManager.setMode(.fullscreen)
                }
                Button("Open Studio Hub", systemImage: "square.stack") {
                    overlayManager.openFullStudio()
                }
                Button("Agent Settings", systemImage: "gearshape") {
                    overlayManager.acquireKeyWindowForInput()
                    showSettingsSheet = true
                }
                Button("Open Builder", systemImage: "hammer") {
                    sharedModel.openBuilder(tab: sharedModel.activeBuilderTab)
                }
                Button("Open Linux CLI", systemImage: "terminal") {
                    sharedModel.openLinuxWorkspace(tab: sharedModel.activeLinuxTab)
                }
                Divider()
                Button("Close Agent", systemImage: "xmark", role: .destructive) {
                    closeFloatingModeCompletely()
                }
            }
            .overlay {
                if status.hasPendingQuestions {
                    Capsule()
                        .strokeBorder(
                            Color.orange.opacity(questionPulse ? 0.95 : 0.35),
                            lineWidth: questionPulse ? 2.0 : 1.0
                        )
                        .opacity(appearsActive ? 1.0 : 0.55)
                        .allowsHitTesting(false)
                } else if agentManager.isIncognito {
                    Capsule()
                        .strokeBorder(Color.indigo.opacity(0.65), lineWidth: 1.4)
                        .opacity(appearsActive ? 1.0 : 0.55)
                        .allowsHitTesting(false)
                }
            }
            .shadow(
                color: status.hasPendingQuestions
                    ? Color.orange.opacity((questionPulse ? 0.42 : 0.14) * (appearsActive ? 1.0 : 0.45))
                    : (agentManager.isIncognito
                        ? Color.indigo.opacity(appearsActive ? 0.24 : 0.11)
                        : Color.black.opacity(appearsActive ? 0.18 : 0.08)),
                radius: appearsActive ? (status.hasPendingQuestions ? 12 : 8) : 5,
                y: appearsActive ? 4 : 2
            )
            .animation(.easeInOut(duration: 0.2), value: appearsActive)
        }
    }

    @ViewBuilder
    private var pillStatusIndicator: some View {
        if isPillVoiceActive {
            if voiceController.isMuted {
                Image(systemName: "mic.slash.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            } else {
                Circle()
                    .fill(Color.red)
                    .frame(width: 8, height: 8)
            }
        } else if status.hasPendingQuestions {
            Circle()
                .fill(Color.orange)
                .frame(width: 8, height: 8)
                .scaleEffect(questionPulse ? 1.25 : 0.85)
        } else if status.isRunning {
            ProgressView()
                .controlSize(.mini)
                .tint(agentManager.isIncognito ? Color.indigo : Color.accentColor)
        } else if agentManager.isIncognito {
            LCAgentIncognitoHatIcon(size: 17)
                .foregroundStyle(.indigo)
        } else {
            Image(systemName: "sparkles")
                .font(.subheadline.weight(.semibold))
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
            if !live.isEmpty {
                return live
            }
            return voiceController.isMuted ? "Muted" : "Listening…"
        }
        if status.hasPendingQuestions {
            return "Agent Needs Input"
        }
        if status.isRunning {
            return status.phaseText.isEmpty ? "Working…" : status.phaseText
        }
        if agentManager.isIncognito {
            return "Incognito"
        }
        return pillContextTitle
    }

    private var pillSecondaryLabel: String? {
        if isPillVoiceFinishing {
            return "Sending voice prompt…"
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

    // MARK: - Modes 2 & 3: Scalable Floating Window ↔ True Full Screen

    private func expandedOverlayContainer(
        in geo: GeometryProxy,
        safeTop: CGFloat,
        safeBottom: CGFloat,
        safeLeading: CGFloat,
        safeTrailing: CGFloat
    ) -> some View {
        let isFullScreen = overlayManager.mode == .fullscreen

        // Safe usable region inside window safe area
        let safeW = max(300, geo.size.width - safeLeading - safeTrailing)
        let safeH = max(300, geo.size.height - safeTop - safeBottom)
        let maxFloatingW = max(300, safeW - 16)
        let maxFloatingH = max(300, safeH - 16)
        let minFloatingW = min(300, maxFloatingW)
        let minFloatingH = min(300, maxFloatingH)

        let defaultW = min(max(safeW - 20, minFloatingW), min(384, maxFloatingW))
        let defaultH = min(max(safeH * 0.56, 360), min(560, maxFloatingH))
        let defaultSize = CGSize(
            width: min(max(defaultW, minFloatingW), maxFloatingW),
            height: min(max(defaultH, minFloatingH), maxFloatingH)
        )

        let savedOrDefaultSize = overlayManager.savedFloatingSize ?? defaultSize
        let baseFloatingSize = CGSize(
            width: min(max(savedOrDefaultSize.width, minFloatingW), maxFloatingW),
            height: min(max(savedOrDefaultSize.height, minFloatingH), maxFloatingH)
        )

        let liveFloatingSize = CGSize(
            width: min(max(baseFloatingSize.width + floatingResizeDelta.width, minFloatingW), maxFloatingW),
            height: min(max(baseFloatingSize.height + floatingResizeDelta.height, minFloatingH), maxFloatingH)
        )

        let actualResizeDW = liveFloatingSize.width - baseFloatingSize.width
        let actualResizeDH = liveFloatingSize.height - baseFloatingSize.height

        let defaultFloatingCenter = CGPoint(
            x: safeLeading + safeW * 0.5,
            y: geo.size.height - safeBottom - 10 - baseFloatingSize.height * 0.5
        )
        let baseFloatingCenter = overlayManager.savedFloatingCenter ?? defaultFloatingCenter

        let minCenterX = safeLeading + 10 + liveFloatingSize.width * 0.5
        let maxCenterX = max(minCenterX, geo.size.width - safeTrailing - 10 - liveFloatingSize.width * 0.5)
        let minCenterY = safeTop + 10 + liveFloatingSize.height * 0.5
        let maxCenterY = max(minCenterY, geo.size.height - safeBottom - 10 - liveFloatingSize.height * 0.5)

        let rawCenterX = baseFloatingCenter.x + floatingDragTranslation.width + actualResizeDW * 0.5
        let rawCenterY = baseFloatingCenter.y + floatingDragTranslation.height + actualResizeDH * 0.5
        let clampedCenterX = min(max(rawCenterX, minCenterX), maxCenterX)
        let clampedCenterY = min(max(rawCenterY, minCenterY), maxCenterY)

        let targetWidth = isFullScreen ? geo.size.width : liveFloatingSize.width
        let targetHeight = isFullScreen ? geo.size.height : liveFloatingSize.height
        let targetCenterX = isFullScreen ? geo.size.width * 0.5 : clampedCenterX
        let targetCenterY = isFullScreen ? geo.size.height * 0.5 : clampedCenterY
        let cornerRadius: CGFloat = isFullScreen ? 0 : 28

        let headerDragGesture = DragGesture(
            minimumDistance: isFullScreen ? 10_000 : 6,
            coordinateSpace: .named(Self.overlayCoordinateSpaceName)
        )
        .updating($floatingDragTranslation) { value, state, _ in
            guard !isFullScreen else { return }
            state = value.translation
        }
        .onEnded { value in
            guard !isFullScreen else { return }
            let projectedDX = value.translation.width
                + (value.predictedEndTranslation.width - value.translation.width) * 0.25
            let projectedDY = value.translation.height
                + (value.predictedEndTranslation.height - value.translation.height) * 0.25
            let finalMinX = safeLeading + 10 + baseFloatingSize.width * 0.5
            let finalMaxX = max(finalMinX, geo.size.width - safeTrailing - 10 - baseFloatingSize.width * 0.5)
            let finalMinY = safeTop + 10 + baseFloatingSize.height * 0.5
            let finalMaxY = max(finalMinY, geo.size.height - safeBottom - 10 - baseFloatingSize.height * 0.5)
            let finalX = min(max(baseFloatingCenter.x + projectedDX, finalMinX), finalMaxX)
            let finalY = min(max(baseFloatingCenter.y + projectedDY, finalMinY), finalMaxY)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                overlayManager.savedFloatingSize = baseFloatingSize
                overlayManager.savedFloatingCenter = CGPoint(x: finalX, y: finalY)
            }
        }

        let cornerResizeGesture = DragGesture(
            minimumDistance: 4,
            coordinateSpace: .named(Self.overlayCoordinateSpaceName)
        )
        .updating($floatingResizeDelta) { value, state, _ in
            state = value.translation
        }
        .onEnded { value in
            let finalSize = CGSize(
                width: min(max(baseFloatingSize.width + value.translation.width, minFloatingW), maxFloatingW),
                height: min(max(baseFloatingSize.height + value.translation.height, minFloatingH), maxFloatingH)
            )
            let finalDW = finalSize.width - baseFloatingSize.width
            let finalDH = finalSize.height - baseFloatingSize.height
            let finalMinX = safeLeading + 10 + finalSize.width * 0.5
            let finalMaxX = max(finalMinX, geo.size.width - safeTrailing - 10 - finalSize.width * 0.5)
            let finalMinY = safeTop + 10 + finalSize.height * 0.5
            let finalMaxY = max(finalMinY, geo.size.height - safeBottom - 10 - finalSize.height * 0.5)
            let finalCenterX = min(max(baseFloatingCenter.x + finalDW * 0.5, finalMinX), finalMaxX)
            let finalCenterY = min(max(baseFloatingCenter.y + finalDH * 0.5, finalMinY), finalMaxY)
            overlayManager.savedFloatingSize = finalSize
            overlayManager.savedFloatingCenter = CGPoint(x: finalCenterX, y: finalCenterY)
        }

        return VStack(spacing: 0) {
            // Top Header (Draggable grabber + title in Floating mode; clean safe-area header in Full Screen)
            VStack(spacing: 4) {
                if !isFullScreen {
                    Capsule()
                        .fill(Color.secondary.opacity(0.45))
                        .frame(width: 38, height: 4.5)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                }

                expandedCardHeader
                    .padding(.horizontal, 12)
                    .padding(.top, isFullScreen ? 6 : 0)
                    .padding(.bottom, 6)
            }
            .contentShape(Rectangle())
            .gesture(headerDragGesture)

            Divider()
                .opacity(0.22)

            // Embedded Live Agent Chat (preserved identity across Floating ↔ Full Screen)
            LCAgentChatView(
                onOpenFileInIDE: { filePath in
                    overlayManager.setMode(.minimized)
                    sharedModel.openBuilder(
                        tab: .editor,
                        projectId: agentManager.activeProjectId,
                        filePath: filePath
                    )
                },
                onOpenDump: { _ in
                    overlayManager.setMode(.minimized)
                    sharedModel.openStudio(section: .dumps)
                },
                presentationMode: .floatingOverlay
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.top, isFullScreen ? safeTop : 0)
        .padding(.bottom, isFullScreen ? safeBottom : 0)
        .padding(.leading, isFullScreen ? safeLeading : 0)
        .padding(.trailing, isFullScreen ? safeTrailing : 0)
        .frame(width: targetWidth, height: targetHeight)
        .background {
            if isFullScreen {
                Color(uiColor: .systemBackground)
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.clear)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            if !isFullScreen {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        status.hasPendingQuestions
                            ? Color.orange.opacity(0.65)
                            : (agentManager.isIncognito ? Color.indigo.opacity(0.55) : Color.white.opacity(0.18)),
                        lineWidth: (status.hasPendingQuestions || agentManager.isIncognito) ? 1.5 : 0.75
                    )
                    .opacity(appearsActive ? 1.0 : 0.5)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !isFullScreen {
                FloatingResizeCornerHandle(isActive: isResizingFloating)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .gesture(cornerResizeGesture)
                    .accessibilityLabel("Resize Floating Agent Window")
                    .accessibilityHint("Drag to scale window width and height")
            }
        }
        .shadow(
            color: isFullScreen ? .clear : Color.black.opacity(appearsActive ? 0.28 : 0.12),
            radius: isFullScreen ? 0 : (appearsActive ? 22 : 12),
            y: isFullScreen ? 0 : (appearsActive ? 8 : 4)
        )
        .animation(.easeInOut(duration: 0.2), value: appearsActive)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            if overlayManager.mode == .fullscreen {
                overlayManager.updateInteractiveFrame(frame, for: .fullscreen)
            } else if overlayManager.mode == .floating {
                overlayManager.updateInteractiveFrame(frame, for: .floating)
            }
        }
        .position(x: targetCenterX, y: targetCenterY)
    }

    private var expandedCardHeader: some View {
        let isFullScreen = overlayManager.mode == .fullscreen

        return GlassEffectContainer(spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    if agentManager.isIncognito {
                        LCAgentIncognitoHatIcon(size: 16)
                            .foregroundStyle(.indigo)
                    } else {
                        Circle()
                            .fill(headerStatusColor)
                            .frame(width: 8, height: 8)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(agentManager.isIncognito ? "AI Agent · Incognito" : "AI Agent")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(compactHeaderSubtitle)
                            .font(.caption2)
                            .foregroundStyle(
                                status.hasPendingQuestions
                                    ? Color.orange
                                    : (agentManager.isIncognito ? Color.indigo : Color.secondary)
                            )
                            .lineLimit(1)
                    }
                }
                .layoutPriority(0)

                Spacer(minLength: 4)

                // 4 Official Controls: Menu, Full Screen ↔ Floating, Minimize to Pill, Close
                HStack(spacing: 0) {
                    Menu {
                        Button("Agent Settings", systemImage: "gearshape") {
                            overlayManager.acquireKeyWindowForInput()
                            showSettingsSheet = true
                        }
                        if activeDebugManager != nil {
                            Button("Debug Inspector", systemImage: "waveform.path.ecg") {
                                overlayManager.acquireKeyWindowForInput()
                                showInspectorSheet = true
                            }
                        }
                        Button("Open Studio Hub", systemImage: "square.stack") {
                            overlayManager.openFullStudio()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.medium))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Agent Options")

                    Button {
                        overlayManager.toggleFullScreen()
                    } label: {
                        Image(systemName: isFullScreen
                              ? "arrow.down.right.and.arrow.up.left"
                              : "arrow.up.left.and.arrow.down.right")
                            .font(.callout.weight(.medium))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(isFullScreen ? "Floating Window" : "Full Screen")

                    Button {
                        overlayManager.setMode(.minimized)
                    } label: {
                        Image(systemName: "minus")
                            .font(.body.weight(.semibold))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Minimize to Pill")

                    Button {
                        closeFloatingModeCompletely()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Close Agent")
                }
                .foregroundStyle(.primary)
                .glassEffect(.regular.interactive(), in: .capsule)
                .fixedSize()
            }
        }
    }

    // MARK: - Actions & Voice Helpers

    private func handoffPillVoiceDraftIfNeeded() {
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

    private func expandPillToFloatingChat() {
        guard !isDraggingPill && Date().timeIntervalSince(lastPillDragEndedAt) > 0.18 else {
            return
        }
        handoffPillVoiceDraftIfNeeded()
        overlayManager.setMode(.floating)
    }

    private func togglePillVoiceMute() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.impactOccurred()
        voiceController.toggleMute(ownerID: Self.pillVoiceOwnerID)
    }

    private func startPillVoiceDictation() {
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

    private func closeFloatingModeCompletely() {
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
        pillContextTitle
    }

    private var headerStatusColor: Color {
        if status.hasPendingQuestions { return .orange }
        if status.isRunning { return .cyan }
        if activeDebugManager?.isConnected == true { return .green }
        return .secondary
    }

    private var compactHeaderSubtitle: String {
        if activeDebugManager != nil {
            return "Debug Live"
        }
        return overlayManager.mode == .fullscreen ? "Full Screen" : "Floating"
    }
}

// MARK: - Floating Window Bottom-Trailing Resize Grip

private struct FloatingResizeCornerHandle: View {
    let isActive: Bool

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.clear
            Canvas { context, size in
                let color = isActive ? Color.accentColor : Color.secondary.opacity(0.55)
                let style = StrokeStyle(lineWidth: 2, lineCap: .round)

                var outer = Path()
                outer.move(to: CGPoint(x: size.width - 14, y: size.height - 6))
                outer.addLine(to: CGPoint(x: size.width - 6, y: size.height - 14))
                context.stroke(outer, with: .color(color), style: style)

                var inner = Path()
                inner.move(to: CGPoint(x: size.width - 9, y: size.height - 6))
                inner.addLine(to: CGPoint(x: size.width - 6, y: size.height - 9))
                context.stroke(inner, with: .color(color), style: style)
            }
            .frame(width: 24, height: 24)
            .padding(6)
        }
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
