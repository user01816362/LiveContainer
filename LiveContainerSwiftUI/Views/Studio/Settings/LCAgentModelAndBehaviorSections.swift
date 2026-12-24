//
//  LCAgentModelAndBehaviorSections.swift
//  LiveContainerSwiftUI
//
//  Model selection, fallback model, behavior & safety controls, and background execution status sections.
//

import SwiftUI

// MARK: - Model Selection Section

struct LCAgentModelSelectionSection: View {
    let activeModelDisplayID: String
    @Binding var customModelIDDraft: String
    let defaultModelPlaceholder: String
    let isAppleOnDevice: Bool
    let isLoadingModels: Bool
    let isUsingFallbackModels: Bool
    let availableModelCount: Int
    let onOpenPicker: () -> Void
    let onRefreshModels: () -> Void

    var body: some View {
        Section {
            Button(action: onOpenPicker) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Active Model")
                            .foregroundStyle(.primary)
                        Text(activeModelDisplayID)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if isLoadingModels {
                        ProgressView()
                            .controlSize(.small)
                    } else if isAppleOnDevice {
                        LCAgentBadgePill("System Managed", tint: .secondary)
                    } else {
                        if isUsingFallbackModels {
                            LCAgentBadgePill("Defaults (\(availableModelCount))", tint: .orange)
                        } else {
                            Text("\(availableModelCount)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isAppleOnDevice)

            VStack(alignment: .leading, spacing: 4) {
                Text("Custom ID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(defaultModelPlaceholder, text: $customModelIDDraft, axis: .vertical)
                    .lineLimit(1...3)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                    .disabled(isAppleOnDevice)
                    .accessibilityLabel("Custom Model ID")

                if isAppleOnDevice {
                    Text("Custom model IDs are unavailable for Apple Foundation Models; the system-managed on-device model is always used.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Button(action: onRefreshModels) {
                Label("Refresh Model Catalog", systemImage: "arrow.clockwise")
            }
            .disabled(isLoadingModels || isAppleOnDevice)
        } header: {
            Text("Model")
        } footer: {
            Text(
                isAppleOnDevice
                    ? "Apple Foundation Models uses the on-device system model provided by iOS."
                    : "Leave Custom ID blank to fall back to the provider's default model, or browse live models above."
            )
        }
    }
}

// MARK: - Fallback Model Section

struct LCAgentFallbackModelSection: View {
    let primaryProvider: LCAgentProviderKind
    let primaryModelID: String
    @Binding var fallbackProvider: LCAgentProviderKind?
    @Binding var fallbackModelId: String
    let fallbackProviderHasCredentials: Bool
    let availableModels: [LCAgentModelOption]
    let onPersist: () -> Void

    private var trimmedModelID: String {
        fallbackModelId.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isApplePrimary: Bool {
        primaryProvider == .appleFoundationModels
    }

    private var effectiveFallbackProvider: LCAgentProviderKind? {
        if let explicit = fallbackProvider {
            return explicit
        }
        return isApplePrimary ? nil : primaryProvider
    }

    private var isRedundantFallback: Bool {
        guard !trimmedModelID.isEmpty, let targetProvider = effectiveFallbackProvider else {
            return false
        }
        let trimmedPrimary = primaryModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        return targetProvider == primaryProvider
            && trimmedModelID.caseInsensitiveCompare(trimmedPrimary) == .orderedSame
    }

    private var isMissingFallbackCredentials: Bool {
        guard effectiveFallbackProvider != nil else { return false }
        guard !trimmedModelID.isEmpty || fallbackProvider != nil else { return false }
        return !fallbackProviderHasCredentials
    }

    var body: some View {
        Section {
            Picker("Provider", selection: $fallbackProvider) {
                if isApplePrimary {
                    Text("None (Select a cloud provider)")
                        .tag(Optional<LCAgentProviderKind>.none)
                } else {
                    Text("Same as primary")
                        .tag(Optional<LCAgentProviderKind>.none)
                }
                ForEach(LCAgentProviderKind.allCases.filter { $0 != .appleFoundationModels }) { provider in
                    Label(provider.displayName, systemImage: provider.systemImage)
                        .tag(Optional(provider))
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Model ID")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    TextField(
                        isApplePrimary && fallbackProvider == nil ? "Select a cloud provider above" : "Model ID (optional)",
                        text: $fallbackModelId
                    )
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.subheadline.monospaced())
                    .disabled(isApplePrimary && fallbackProvider == nil)
                    .accessibilityLabel("Fallback Model ID")

                    if !availableModels.isEmpty {
                        Menu("Pick") {
                            ForEach(availableModels) { model in
                                Button {
                                    fallbackModelId = model.id
                                    onPersist()
                                } label: {
                                    if model.id == trimmedModelID {
                                        Label(model.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(model.displayName)
                                    }
                                }
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .buttonStyle(.borderless)
                        .frame(minHeight: 36)
                        .disabled(isApplePrimary && fallbackProvider == nil)
                    }

                    if !trimmedModelID.isEmpty {
                        Button("Clear") {
                            fallbackModelId = ""
                            onPersist()
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .buttonStyle(.borderless)
                        .frame(minHeight: 36)
                    }
                }
            }

            if isApplePrimary && fallbackProvider == nil {
                Text("Apple Foundation Models cannot be used as a fallback provider. Choose a cloud provider above to enable automatic failover.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if isRedundantFallback {
                Label(
                    "Fallback matches the primary provider and model (\(primaryProvider.displayName) · \(trimmedModelID)), so automatic failover will not trigger.",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }

            if isMissingFallbackCredentials, let targetProvider = effectiveFallbackProvider {
                Label(
                    "Missing API credentials for \(targetProvider.displayName). Configure credentials for \(targetProvider.displayName) before failover can succeed.",
                    systemImage: "key.slash.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
        } header: {
            Text("Fallback Model")
        } footer: {
            Text("Optional backup model used automatically if the primary model hits a rate limit or fails before replying.")
        }
    }
}

// MARK: - Behavior & Safety Controls Section

struct LCAgentBehaviorSettingsSection: View {
    let activeProvider: LCAgentProviderKind
    let selectedModelID: String
    let isIncognito: Bool
    @Binding var enableThinking: Bool
    @Binding var reasoningEffort: LCAgentReasoningEffort
    @Binding var autoCheckpoint: Bool
    @Binding var maxTurns: Int
    @Binding var agentMode: LCAgentMode

    private var isAppleOnDevice: Bool {
        activeProvider == .appleFoundationModels
    }

    private var usesReasoningEffortOnly: Bool {
        switch activeProvider {
        case .openAI, .azureOpenAI, .xAI, .groq:
            return true
        case .anthropic, .gemini, .awsBedrock, .deepSeek, .openRouter, .mistral, .custom, .appleFoundationModels:
            return false
        }
    }

    private var isOpenAIOSeriesModel: Bool {
        guard activeProvider == .openAI || activeProvider == .azureOpenAI else { return false }
        let lower = selectedModelID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "o1" || lower.hasPrefix("o1-")
            || lower == "o3" || lower.hasPrefix("o3-")
            || lower == "o4" || lower.hasPrefix("o4-")
    }

    var body: some View {
        Section {
            if !usesReasoningEffortOnly {
                Toggle(isOn: $enableThinking) {
                    Label("Extended Thinking", systemImage: "brain.head.profile")
                }
                .disabled(isAppleOnDevice)
            }

            Picker(selection: $reasoningEffort) {
                ForEach(LCAgentReasoningEffort.allCases) { effort in
                    if effort == .auto {
                        Text("\(effort.displayName) (Recommended)")
                            .tag(effort)
                    } else {
                        Text(effort.displayName)
                            .tag(effort)
                    }
                }
            } label: {
                Label("Reasoning Effort", systemImage: "gauge.with.dots.needle.67percent")
            }
            .disabled(isAppleOnDevice || (!usesReasoningEffortOnly && !enableThinking))

            if isAppleOnDevice {
                Label(
                    "Apple Foundation Models runs on-device without configurable Extended Thinking or Reasoning Effort.",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if usesReasoningEffortOnly {
                HStack(spacing: 8) {
                    if reasoningEffort == .auto {
                        LCAgentBadgePill("Recommended", systemImage: "sparkles", tint: .purple)
                    } else if reasoningEffort.isDisabled {
                        LCAgentBadgePill("Disabled", systemImage: "slash.circle", tint: .secondary)
                    }
                    Text(reasoningEffort.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(
                    isOpenAIOSeriesModel
                        ? "\(activeProvider.displayName) configures \(selectedModelID) via Reasoning Effort (o-series models always use internal reasoning)."
                        : "\(activeProvider.displayName) configures reasoning directly via Reasoning Effort rather than a separate Extended Thinking toggle."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            } else if !enableThinking {
                Text("Enable Extended Thinking above to configure reasoning effort for \(activeProvider.displayName).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    if reasoningEffort == .auto {
                        LCAgentBadgePill("Recommended", systemImage: "sparkles", tint: .purple)
                    } else if reasoningEffort.isDisabled {
                        LCAgentBadgePill("Disabled", systemImage: "slash.circle", tint: .secondary)
                    }
                    Text(reasoningEffort.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Thinking & Reasoning")
        } footer: {
            Text(
                isAppleOnDevice
                    ? "Switch to a cloud provider to configure Extended Thinking or Reasoning Effort."
                    : "Auto (Recommended) saves tokens by using each provider's native dynamic thinking: Anthropic Adaptive Thinking, Gemini dynamic budget (-1 / thinkingLevel), OpenAI model-aware effort, and OpenRouter unified reasoning."
            )
        }

        Section {
            Toggle(isOn: $autoCheckpoint) {
                Label("Auto-Checkpoint Before Edits", systemImage: "clock.arrow.trianglehead.counterclockwise.rotate.90")
            }
            .disabled(isIncognito)

            if isIncognito {
                Label(
                    "Paused while Incognito Mode is active — automatic checkpoints are not written to disk.",
                    systemImage: "eye.slash"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Picker("Agent Mode", selection: $agentMode) {
                ForEach(LCAgentMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            Stepper(value: $maxTurns, in: 0...500, step: 5) {
                LabeledContent("Max Turns") {
                    Text(maxTurns == 0 ? "Unlimited" : "\(maxTurns)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Agent Loop & Safety")
        } footer: {
            Text("0 = unlimited (stop anytime with Interrupt). With a finite limit, the agent gets budget notices, a final summary step with tools disabled, and a Resume prompt. When Auto-Checkpoint is enabled, LiveContainer snapshots the active project using APFS copy-on-write before the agent modifies files.")
        }
    }
}

// MARK: - Background Execution Status Section

struct LCAgentBackgroundStatusSection: View {
    let note: String

    var body: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "bolt.badge.clock.fill")
                    .foregroundStyle(.tint)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Background Continuation")
                        .font(.subheadline.weight(.semibold))
                    Text(note.isEmpty ? "Agent turns persist state after every step and request iOS background execution time when you switch apps." : note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("Execution Runtime")
        }
    }
}
