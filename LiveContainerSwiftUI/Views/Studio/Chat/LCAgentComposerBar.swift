//
//  LCAgentComposerBar.swift
//  LiveContainerSwiftUI
//
//  Floating Liquid Glass multimodal composer bar, context pills strip,
//  input capsule, and quick context attachment pills.
//

import SwiftUI
import UIKit

// MARK: - Floating Liquid Glass Multimodal Composer

struct LCAgentComposerBar: View {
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

                contextPillsStrip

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

                inputCapsule
            }
        }
        .padding(.top, 6)
    }

    private var contextPillsStrip: some View {
        let dumpAttachments = attachments.filter { $0.id.hasPrefix("context.dump.") }
        return Group {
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
        }
    }

    private var inputCapsule: some View {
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
