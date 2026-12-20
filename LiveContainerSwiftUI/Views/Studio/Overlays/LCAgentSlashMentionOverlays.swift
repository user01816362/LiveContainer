//
//  LCAgentSlashMentionOverlays.swift
//  LiveContainerSwiftUI
//
//  Modular Liquid Glass UI overlays for the AI Agent chat experience:
//  - Custom vector Incognito detective fedora hat + glasses icon & status banner
//  - Real-time multi-band voice waveform visualizer
//  - Floating `/` Slash Command & `SKILL.md` autocomplete palette
//  - Floating `@` Context Mention autocomplete palette
//  - Removable queued `/skill` and `@mention` context chips strip
//

import SwiftUI
import UIKit

// MARK: - Custom Vector Incognito Hat & Glasses Icon

struct LCAgentIncognitoHatIcon: View {
    var size: CGFloat = 20

    var body: some View {
        ZStack {
            LCAgentIncognitoFedoraShape()
                .fill(style: FillStyle(eoFill: true))

            LCAgentIncognitoGlassesShape()
                .stroke(
                    style: StrokeStyle(
                        lineWidth: max(1.35, size * 0.095),
                        lineCap: .round,
                        lineJoin: .round
                    )
                )
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private struct LCAgentIncognitoFedoraShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * w, y: rect.minY + y * h)
        }

        var path = Path()

        // Classic pinched fedora crown (above hat band)
        path.move(to: p(0.24, 0.37))
        path.addLine(to: p(0.32, 0.14))
        path.addQuadCurve(to: p(0.41, 0.10), control: p(0.35, 0.10))
        path.addQuadCurve(to: p(0.50, 0.135), control: p(0.46, 0.115))
        path.addQuadCurve(to: p(0.59, 0.10), control: p(0.54, 0.115))
        path.addQuadCurve(to: p(0.68, 0.14), control: p(0.65, 0.10))
        path.addLine(to: p(0.76, 0.37))
        path.closeSubpath()

        // Sweeping fedora brim (cleanly separated from crown to form crisp hat band)
        let brimRect = CGRect(
            x: rect.minX + w * 0.05,
            y: rect.minY + h * 0.43,
            width: w * 0.90,
            height: h * 0.105
        )
        path.addRoundedRect(
            in: brimRect,
            cornerSize: CGSize(width: brimRect.height * 0.5, height: brimRect.height * 0.5)
        )

        return path
    }
}

private struct LCAgentIncognitoGlassesShape: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height

        let radius = min(w, h) * 0.155
        let lensCenterY = rect.minY + h * 0.74
        let leftCenterX = rect.minX + w * 0.285
        let rightCenterX = rect.minX + w * 0.715

        var path = Path()

        // Left round lens
        let leftLensRect = CGRect(
            x: leftCenterX - radius,
            y: lensCenterY - radius,
            width: radius * 2,
            height: radius * 2
        )
        path.addEllipse(in: leftLensRect)

        // Right round lens
        let rightLensRect = CGRect(
            x: rightCenterX - radius,
            y: lensCenterY - radius,
            width: radius * 2,
            height: radius * 2
        )
        path.addEllipse(in: rightLensRect)

        // Curved nose bridge connecting both lenses
        let bridgeStart = CGPoint(x: leftCenterX + radius * 0.96, y: lensCenterY - radius * 0.12)
        let bridgeEnd = CGPoint(x: rightCenterX - radius * 0.96, y: lensCenterY - radius * 0.12)
        let bridgeControl = CGPoint(x: rect.midX, y: lensCenterY - radius * 0.62)
        path.move(to: bridgeStart)
        path.addQuadCurve(to: bridgeEnd, control: bridgeControl)

        return path
    }
}

// MARK: - Real-Time Multi-Band Voice Frequency (Hz) Waveform Visualizer

struct LCAgentLiveVoiceWaveformView: View {
    let bands: [Float]
    let dominantHz: Int
    var tint: Color = .red
    var barWidth: CGFloat = 3
    var barSpacing: CGFloat = 2.5
    var maxBarHeight: CGFloat = 20
    var minBarHeight: CGFloat = 4
    var showHzLabel: Bool = true
    var isMuted: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            HStack(alignment: .center, spacing: barSpacing) {
                ForEach(Array(normalizedBands.enumerated()), id: \.offset) { index, level in
                    let height = isMuted
                        ? minBarHeight
                        : (minBarHeight + CGFloat(level) * max(0, maxBarHeight - minBarHeight))
                    Capsule(style: .continuous)
                        .fill(isMuted ? Color.secondary.opacity(0.45) : barColor(for: index, level: level))
                        .frame(width: barWidth, height: height)
                }
            }
            .frame(height: maxBarHeight)
            .animation(.interpolatingSpring(stiffness: 340, damping: 24), value: normalizedBands)
            .animation(.snappy(duration: 0.2), value: isMuted)

            if showHzLabel {
                if isMuted {
                    HStack(spacing: 3) {
                        Image(systemName: "mic.slash.fill")
                            .font(.caption2.weight(.semibold))
                            .accessibilityHidden(true)
                        Text("Muted")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
                } else {
                    Text(dominantHz > 0 ? "\(dominantHz) Hz" : "Live")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(dominantHz > 0 ? tint : .secondary)
                        .lineLimit(1)
                        .frame(minWidth: 42, alignment: .leading)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            isMuted
                ? "Voice muted"
                : (dominantHz > 0 ? "Voice level active, \(dominantHz) hertz" : "Listening for voice")
        )
        .accessibilityValue(isMuted ? "Tap to unmute" : "")
    }

    private var normalizedBands: [Float] {
        if isMuted {
            return Array(repeating: Float(0), count: 7)
        }
        let source = bands.isEmpty ? Array(repeating: Float(0), count: 7) : bands
        return source.map { value in
            guard value.isFinite else { return 0 }
            return min(max(value, 0), 1)
        }
    }

    private func barColor(for index: Int, level: Float) -> Color {
        let intensity = 0.45 + Double(level) * 0.55
        if index == 2 || index == 3 || index == 4 {
            return tint.opacity(intensity)
        }
        return tint.opacity(intensity * 0.82)
    }
}

// MARK: - Incognito Active Status Banner

struct LCAgentIncognitoBannerView: View {
    let onExit: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            LCAgentIncognitoHatIcon(size: 16)
                .foregroundStyle(.indigo)

            Text("Incognito Chat · Disappears on exit")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)

            Spacer(minLength: 4)

            Button(action: onExit) {
                Text("Exit")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.indigo)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 30)
                    .background(Color.indigo.opacity(0.16), in: Capsule())
                    .frame(minWidth: 44, minHeight: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Exit Incognito Chat")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(minHeight: 40)
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.indigo.opacity(0.11))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.indigo.opacity(0.32), lineWidth: 0.9)
        }
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Floating `/` Slash Command & Skill Palette

struct LCAgentSlashPaletteView: View {
    let suggestions: [LCAgentSlashSuggestion]
    let onSelect: (LCAgentSlashSuggestion) -> Void
    let onDismiss: () -> Void

    private var listHeight: CGFloat {
        min(CGFloat(suggestions.count) * 56 + 8, 240)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "command")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text("Slash Commands & Skills")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Text("\(suggestions.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())

                Spacer(minLength: 4)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss slash command suggestions")
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 2)

            Divider()
                .opacity(0.22)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(suggestions) { suggestion in
                        Button {
                            onSelect(suggestion)
                        } label: {
                            HStack(spacing: 10) {
                                suggestionIcon(for: suggestion)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(suggestion.trigger)
                                            .font(.subheadline.monospaced().weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)

                                        Text(suggestion.badge)
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(badgeTint(for: suggestion))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(badgeTint(for: suggestion).opacity(0.14), in: Capsule())
                                            .lineLimit(1)
                                    }

                                    Text(suggestion.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }

                                Spacer(minLength: 4)

                                Image(systemName: "arrow.up.left")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(suggestion.trigger), \(suggestion.badge), \(suggestion.subtitle)")
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(height: listHeight)
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .shadow(color: Color.black.opacity(0.14), radius: 14, y: 4)
        .padding(.horizontal, 12)
    }

    @ViewBuilder
    private func suggestionIcon(for suggestion: LCAgentSlashSuggestion) -> some View {
        let tint = badgeTint(for: suggestion)
        Group {
            if case .builtin(.incognito) = suggestion.kind {
                LCAgentIncognitoHatIcon(size: 16)
                    .foregroundStyle(tint)
            } else {
                Image(systemName: suggestion.iconName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)
            }
        }
        .frame(width: 32, height: 32)
        .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .accessibilityHidden(true)
    }

    private func badgeTint(for suggestion: LCAgentSlashSuggestion) -> Color {
        switch suggestion.kind {
        case .skill(let skill):
            return skill.scope == .project ? .purple : .indigo
        case .builtin(.incognito):
            return .indigo
        case .builtin(.memory):
            return .purple
        case .builtin(.skills):
            return .indigo
        case .builtin(.search):
            return .blue
        case .builtin(.compact):
            return .orange
        case .builtin:
            return .accentColor
        }
    }
}

// MARK: - Floating `@` Context Mention Palette

struct LCAgentMentionPaletteView: View {
    let suggestions: [LCAgentContextMention]
    let attachedIDs: Set<String>
    let onSelect: (LCAgentContextMention) -> Void
    let onDismiss: () -> Void

    private var listHeight: CGFloat {
        min(CGFloat(suggestions.count) * 56 + 8, 240)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "at")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                Text("Attach Context")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Text("\(suggestions.count)")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())

                Spacer(minLength: 4)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss context mention suggestions")
            }
            .padding(.leading, 14)
            .padding(.trailing, 6)
            .padding(.vertical, 2)

            Divider()
                .opacity(0.22)

            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(suggestions) { mention in
                        let tint = Self.tint(for: mention.kind)
                        let isAlreadyAttached = attachedIDs.contains(mention.id)

                        Button {
                            onSelect(mention)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: mention.iconName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(tint)
                                    .frame(width: 32, height: 32)
                                    .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(mention.label)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)

                                    Text(mention.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }

                                Spacer(minLength: 4)

                                HStack(spacing: 5) {
                                    Text(mention.kind.badgeTitle)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(tint)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(tint.opacity(0.14), in: Capsule())

                                    if isAlreadyAttached {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                            .accessibilityHidden(true)
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(mention.label), \(mention.kind.badgeTitle), \(mention.subtitle)")
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(height: listHeight)
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .shadow(color: Color.black.opacity(0.14), radius: 14, y: 4)
        .padding(.horizontal, 12)
    }

    static func tint(for kind: LCAgentContextMentionKind) -> Color {
        switch kind {
        case .file: return .blue
        case .folder: return .cyan
        case .app: return .green
        case .dump: return .orange
        case .memory: return .purple
        case .linux: return .teal
        }
    }
}

// MARK: - Queued `/skill` & `@mention` Removable Chips Strip

struct LCAgentMentionChipsStrip: View {
    let activeSkill: LCAgentSkillMetadata?
    let mentions: [LCAgentContextMention]
    let onRemoveSkill: () -> Void
    let onRemoveMention: (String) -> Void

    var body: some View {
        if activeSkill != nil || !mentions.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    if let activeSkill {
                        let skillTint: Color = activeSkill.scope == .project ? .purple : .indigo
                        HStack(spacing: 4) {
                            Image(systemName: "wand.and.stars")
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)

                            Text("/\(activeSkill.name)")
                                .font(.caption.monospaced().weight(.semibold))
                                .lineLimit(1)

                            Text(activeSkill.scope.displayName)
                                .font(.caption2.weight(.medium))
                                .opacity(0.8)
                                .lineLimit(1)

                            Button(action: onRemoveSkill) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .frame(minWidth: 32, minHeight: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove /\(activeSkill.name) skill")
                        }
                        .foregroundStyle(skillTint)
                        .padding(.leading, 10)
                        .padding(.trailing, 2)
                        .background {
                            Capsule()
                                .fill(skillTint.opacity(0.14))
                                .padding(.vertical, 3)
                        }
                        .overlay {
                            Capsule()
                                .strokeBorder(skillTint.opacity(0.32), lineWidth: 0.75)
                                .padding(.vertical, 3)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    ForEach(mentions) { mention in
                        let tint = LCAgentMentionPaletteView.tint(for: mention.kind)
                        HStack(spacing: 4) {
                            Image(systemName: mention.iconName)
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)

                            Text(mention.chipTitle)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)

                            Button {
                                onRemoveMention(mention.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .frame(minWidth: 32, minHeight: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(mention.chipTitle) context")
                        }
                        .foregroundStyle(tint)
                        .padding(.leading, 10)
                        .padding(.trailing, 2)
                        .background {
                            Capsule()
                                .fill(tint.opacity(0.14))
                                .padding(.vertical, 3)
                        }
                        .overlay {
                            Capsule()
                                .strokeBorder(tint.opacity(0.30), lineWidth: 0.75)
                                .padding(.vertical, 3)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .padding(.horizontal, 14)
            }
            .scrollIndicators(.hidden)
        }
    }
}
