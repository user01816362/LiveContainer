//
//  LCAgentFloatingPillView.swift
//  LiveContainerSwiftUI
//
//  Minimized Liquid Glass floating pill UI for LCAgentFloatingOverlayView.
//

import SwiftUI
import UIKit

extension LCAgentFloatingOverlayView {

    // MARK: - Mode 1: Minimized Pill

    func collapsedPillContainer(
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
                    pillVoiceMuteButton
                    pillVoiceTranscriptColumn
                } else {
                    pillIdleContent(shouldHugWidth: shouldHugWidth)
                }

                // Trailing Action Cluster (flush-trailing, concentric 36pt controls)
                pillTrailingActions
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

    private var pillVoiceMuteButton: some View {
        let isMuted = voiceController.isMuted
        let pulseScale: CGFloat = 1.0 + CGFloat(voiceController.audioLevel) * 0.22
        let bgColor: Color = isMuted ? Color.secondary.opacity(0.16) : Color.red.opacity(0.18)

        return Button {
            togglePillVoiceMute()
        } label: {
            Image(systemName: isMuted ? "mic.slash.fill" : "mic.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isMuted ? Color.secondary : Color.red)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 38, height: 38)
                .background(bgColor, in: Circle())
                .overlay {
                    if !isMuted {
                        Circle()
                            .stroke(Color.red.opacity(0.45), lineWidth: 1.5)
                            .scaleEffect(pulseScale)
                            .animation(.easeOut(duration: 0.08), value: voiceController.audioLevel)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isMuted ? "Unmute Voice Input" : "Mute Voice Input")
        .accessibilityHint("Tap to toggle microphone silence")
    }

    private var pillVoiceTranscriptColumn: some View {
        let isMuted = voiceController.isMuted
        return VStack(alignment: .leading, spacing: 3) {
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
                    tint: isMuted ? .secondary : .red,
                    barWidth: 3.0,
                    barSpacing: 2.5,
                    maxBarHeight: 15,
                    minBarHeight: 3.5,
                    showHzLabel: true,
                    isMuted: isMuted
                )
                .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isMuted ? "Unmute Voice Input" : "Mute Voice Input")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .layoutPriority(1)
    }

    private func pillIdleContent(shouldHugWidth: Bool) -> some View {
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

    private var pillTrailingActions: some View {
        HStack(spacing: 6) {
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
}
