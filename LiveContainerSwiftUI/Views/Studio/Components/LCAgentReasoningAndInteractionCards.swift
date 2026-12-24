//
//  LCAgentReasoningAndInteractionCards.swift
//  LiveContainerSwiftUI
//
//  Collapsible thinking card, encrypted reasoning capsule, interactive ask-user question card, queued steering chip, and recovery banner.
//

import SwiftUI
import UIKit

// MARK: - Collapsible Thinking Card

struct LCAgentThinkingCard: View {
    let thinkingText: String
    let isStreaming: Bool

    @State private var isExpanded = false
    @State private var showFullText = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if reduceMotion {
                    isExpanded.toggle()
                } else {
                    withAnimation(.snappy(duration: 0.2)) {
                        isExpanded.toggle()
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    if isStreaming {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "brain.head.profile")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Text(isStreaming ? "Thinking…" : "Thought Process")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isStreaming ? "Agent is thinking" : "Agent thought process")
            .accessibilityHint(isExpanded ? "Collapses reasoning text." : "Expands reasoning text.")

            if isExpanded {
                Text(thinkingText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .lineLimit(12)
                    .padding(.bottom, 2)

                Button("View Full Thought Process") { showFullText = true }
                    .font(.caption2.weight(.semibold))
                    .frame(minHeight: 44)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .sheet(isPresented: $showFullText) {
            NavigationStack {
                ScrollView {
                    Text(thinkingText)
                        .font(.footnote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding()
                }
                .navigationTitle("Thought Process")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { showFullText = false }
                    }
                }
            }
        }
    }
}

struct LCAgentEncryptedReasoningCapsule: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.shield")
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
            Text("Encrypted reasoning preserved for next turn")
                .font(.caption2)
                .lineLimit(1)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background {
            Capsule()
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Interactive Ask-User Question Card

struct LCAgentQuestionCard: View {
    let questions: [LCAgentQuestion]
    let onSubmit: ([String: String]) -> Void
    var onCancel: () -> Void = { LCAgentSessionManager.shared.cancelRun() }

    @State private var selectedOptions: [String: String] = [:]
    @State private var customAnswers: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.bubble.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(questions.count == 1 ? "Agent Question" : "Agent Questions (\(questions.count))")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                LCAgentBadgePill("Input Needed", tint: .orange)
            }

            ForEach(questions) { question in
                LCAgentSingleQuestionBlock(
                    question: question,
                    selectedOption: selectedOptions[question.id],
                    customAnswer: customAnswerBinding(for: question.id),
                    onSelectOption: { option in
                        selectedOptions[question.id] = option
                        customAnswers[question.id] = ""
                    }
                )
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Button("Cancel", role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.regular)

                    Button {
                        submitCollectedAnswers()
                    } label: {
                        Label("Submit Answer", systemImage: "paperplane.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .buttonSizing(.flexible)
                    .disabled(!allQuestionsAnswered)
                }

                VStack(spacing: 8) {
                    Button {
                        submitCollectedAnswers()
                    } label: {
                        Label("Submit Answer", systemImage: "paperplane.fill")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .buttonSizing(.flexible)
                    .disabled(!allQuestionsAnswered)

                    Button("Cancel", role: .cancel, action: onCancel)
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .buttonSizing(.flexible)
                }
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.35), lineWidth: 1)
        }
        .onChange(of: questions.map(\.id)) { _, _ in
            selectedOptions = [:]
            customAnswers = [:]
        }
        .onChange(of: questions) { _, _ in
            selectedOptions = [:]
            customAnswers = [:]
        }
    }

    private func customAnswerBinding(for questionID: String) -> Binding<String> {
        Binding(
            get: { customAnswers[questionID] ?? "" },
            set: { customAnswers[questionID] = $0 }
        )
    }

    private var allQuestionsAnswered: Bool {
        guard !questions.isEmpty else { return false }
        return questions.allSatisfy { resolvedAnswer(for: $0) != nil }
    }

    private func resolvedAnswer(for question: LCAgentQuestion) -> String? {
        let custom = customAnswers[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if question.allowFreeText && !custom.isEmpty {
            return custom
        }
        if let chosen = selectedOptions[question.id], !chosen.isEmpty {
            return chosen
        }
        if !custom.isEmpty {
            return custom
        }
        return nil
    }

    private func submitCollectedAnswers() {
        var result: [String: String] = [:]
        for question in questions {
            if let answer = resolvedAnswer(for: question) {
                result[question.id] = answer
            }
        }
        guard !result.isEmpty else { return }
        onSubmit(result)
    }
}

private struct LCAgentSingleQuestionBlock: View {
    let question: LCAgentQuestion
    let selectedOption: String?
    @Binding var customAnswer: String
    let onSelectOption: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question.prompt)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)

            if !question.options.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(question.options.enumerated()), id: \.offset) { _, option in
                        let isSelected = selectedOption == option && customAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

                        Button {
                            customAnswer = ""
                            onSelectOption(option)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                                    .font(.subheadline)
                                    .foregroundStyle(isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                    .accessibilityHidden(true)
                                Text(option)
                                    .font(.subheadline)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(minHeight: 44)
                            .background {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color(uiColor: .tertiarySystemGroupedBackground))
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }

            if question.allowFreeText || question.options.isEmpty {
                TextField(question.options.isEmpty ? "Type your answer…" : "Or enter a custom answer…", text: $customAnswer)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(minHeight: 44)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(uiColor: .tertiarySystemGroupedBackground))
                    }
            }
        }
    }
}

// MARK: - Queued Steering Chip

struct LCAgentQueuedSteerChip: View {
    let text: String
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.turn.down.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tint)
                .padding(.leading, 10)
                .accessibilityHidden(true)
            Text(text)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove queued steer: \(text)")
        }
        .frame(minHeight: 44)
        .glassEffect(.regular, in: .capsule)
    }
}

// MARK: - Contextual Actionable Error & Recovery Banner

struct LCAgentInterruptedBanner: View {
    let title: String
    let detail: String
    let errorKind: LCAgentErrorKind?
    let showResume: Bool
    let onResume: () -> Void
    let onRetry: () -> Void
    let onOpenSettings: () -> Void
    let onSwitchModel: () -> Void
    let onNewSession: () -> Void
    let onDismiss: () -> Void

    @State private var copyTick = 0
    @State private var copied = false

    private var accentColor: Color {
        switch errorKind {
        case .auth, .invalidURL, .serverError:
            return .red
        case .modelNotFound, .rateLimited, .contextFull, .network, .other, .cancelled, .none:
            return .orange
        }
    }

    private var iconName: String {
        switch errorKind {
        case .auth:
            return "key.slash.fill"
        case .invalidURL:
            return "link.badge.plus"
        case .modelNotFound:
            return "cpu"
        case .rateLimited:
            return "hourglass.badge.exclamationmark"
        case .contextFull:
            return "rectangle.stack.badge.minus"
        case .network:
            return "wifi.exclamationmark"
        case .serverError:
            return "server.rack"
        case .cancelled, .other, .none:
            return "exclamationmark.triangle.fill"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: iconName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                HStack(spacing: 0) {
                    if !detail.isEmpty {
                        Button {
                            UIPasteboard.general.string = detail
                            copyTick += 1
                            copied = true
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(copied ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .sensoryFeedback(.success, trigger: copyTick)
                        .accessibilityLabel(copied ? "Error copied" : "Copy error details")
                    }

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss error banner")
                }
                .padding(.vertical, -8)
                .padding(.trailing, -8)
            }

            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    actionButtons(flexible: false)
                    Spacer(minLength: 0)
                }

                VStack(alignment: .leading, spacing: 8) {
                    actionButtons(flexible: true)
                }
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(accentColor.opacity(0.35), lineWidth: 0.9)
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copied = false
        }
    }

    @ViewBuilder
    private func actionButtons(flexible: Bool) -> some View {
        let sizing: ButtonSizing = flexible ? .flexible : .automatic

        if showResume {
            Button(action: onResume) {
                Label("Resume", systemImage: "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .buttonSizing(sizing)

            Button(action: onRetry) {
                Label("Retry", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .buttonSizing(sizing)
        } else {
            switch errorKind {
            case .auth, .invalidURL:
                Button(action: onOpenSettings) {
                    Label("Open Settings", systemImage: "key.fill")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .buttonSizing(sizing)

                Button(action: onRetry) {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .buttonSizing(sizing)

            case .modelNotFound:
                Button(action: onSwitchModel) {
                    Label("Switch Model", systemImage: "sparkles")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .buttonSizing(sizing)

                Button(action: onOpenSettings) {
                    Label("Open Settings", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .buttonSizing(sizing)

            case .contextFull:
                Button(action: onNewSession) {
                    Label("New Session", systemImage: "square.and.pencil")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .buttonSizing(sizing)

            case .rateLimited, .network, .serverError, .other, .cancelled, .none:
                Button(action: onRetry) {
                    Label("Retry", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .buttonSizing(sizing)
            }
        }
    }
}
