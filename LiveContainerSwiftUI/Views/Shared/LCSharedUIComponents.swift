//
//  LCSharedUIComponents.swift
//  LiveContainerSwiftUI
//
//  Shared DRY SwiftUI UI primitives used across LiveContainer tabs, hubs,
//  and inspectors to ensure consistent iOS 27 HIG styling, single-line badge
//  layout stability, and uniform top-bar controls.
//

import SwiftUI

/// Single-line non-truncating status/tag pill badge.
/// Always applies `.lineLimit(1)`, `.fixedSize(horizontal: true, vertical: false)`,
/// and `.layoutPriority(1)` so adjacent titles truncate cleanly before badges do.
struct LCStatusPill: View {
    let text: String
    var systemImage: String? = nil
    var tint: Color = .secondary
    var font: Font = .caption2.weight(.semibold)
    var horizontalPadding: CGFloat = 7
    var verticalPadding: CGFloat = 2.5

    var body: some View {
        HStack(spacing: 3) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(font)
        }
        .foregroundStyle(tint)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(tint.opacity(0.14), in: Capsule())
        .layoutPriority(1)
    }
}

/// Unified top-bar toolbar icon button with optional busy spinner, status dot,
/// and Large Content Viewer accessibility support.
struct LCTopBarStatusButton: View {
    let systemImage: String
    var isBusy: Bool = false
    var badgeColor: Color? = nil
    var accessibilityLabelText: String
    var accessibilityHintText: String? = nil
    var largeContentTitle: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: systemImage)
                    .overlay(alignment: .topTrailing) {
                        if let badgeColor {
                            Circle()
                                .fill(badgeColor)
                                .frame(width: 6, height: 6)
                                .shadow(color: .black.opacity(0.22), radius: 1, y: 0.5)
                                .offset(x: 2, y: -2)
                                .accessibilityHidden(true)
                        }
                    }
            }
        }
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint(accessibilityHintText ?? "")
        .accessibilityShowsLargeContentViewer {
            Label(largeContentTitle, systemImage: systemImage)
        }
    }
}

/// Tight horizontal glass button label that avoids SwiftUI `List`/`Form` `Label`
/// icon-column spacing and blue-on-blue tint collisions on `.glassProminent` buttons.
struct LCGlassButtonLabel: View {
    let title: String
    let systemImage: String
    var prominent: Bool = false
    var fillsWidth: Bool = false
    var isBusy: Bool = false
    var font: Font = .subheadline.weight(.semibold)

    var body: some View {
        let labelContent = HStack(spacing: 6) {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .tint(prominent ? Color.white : nil)
            } else {
                Image(systemName: systemImage)
                    .accessibilityHidden(true)
            }
            Text(title)
        }
        .font(font)
        .lineLimit(1)
        .minimumScaleFactor(0.82)
        .frame(maxWidth: fillsWidth ? .infinity : nil)

        if prominent {
            labelContent
                .foregroundStyle(Color.white)
        } else {
            labelContent
        }
    }
}

/// Payload for rich, non-truncating Liquid Glass result toast banners.
struct LCResultBannerPayload: Identifiable, Equatable, Sendable {
    enum Style: String, Equatable, Sendable {
        case success
        case partial
        case failure
    }

    let id: UUID
    let style: Style
    let title: String
    let detail: String
    let autoDismissAfter: Duration?

    init(
        id: UUID = UUID(),
        style: Style,
        title: String,
        detail: String,
        autoDismissAfter: Duration? = nil
    ) {
        self.id = id
        self.style = style
        self.title = title
        self.detail = detail
        self.autoDismissAfter = autoDismissAfter
    }
}

/// Non-truncating Liquid Glass result toast banner rendered in a continuous rounded rectangle.
struct LCResultToastBanner: View {
    let payload: LCResultBannerPayload
    let onDismiss: () -> Void

    private var iconName: String {
        switch payload.style {
        case .success: "checkmark.circle.fill"
        case .partial: "exclamationmark.triangle.fill"
        case .failure: "xmark.octagon.fill"
        }
    }

    private var accentColor: Color {
        switch payload.style {
        case .success: .green
        case .partial: .orange
        case .failure: .red
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: iconName)
                .font(.title3.weight(.semibold))
                .foregroundStyle(accentColor)
                .padding(.top, 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(payload.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                if !payload.detail.isEmpty {
                    Text(payload.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 4)

            Button(action: onDismiss) {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

/// Reusable bottom Liquid Glass result toast overlay with optional auto-dismissal.
private struct LCResultToastModifier: ViewModifier {
    @Binding var payload: LCResultBannerPayload?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let current = payload {
                    LCResultToastBanner(payload: current) {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                            payload = nil
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: payload)
            .task(id: payload?.id) {
                guard let current = payload, let delay = current.autoDismissAfter else { return }
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                if !Task.isCancelled && payload?.id == current.id {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        payload = nil
                    }
                }
            }
    }
}

/// Reusable bottom Liquid Glass toast overlay with automatic dismissal.
private struct LCToastModifier: ViewModifier {
    @Binding var message: String?
    var duration: Duration = .seconds(2.2)

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let message, !message.isEmpty {
                    Text(message)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: message)
            .task(id: message) {
                guard let current = message, !current.isEmpty else { return }
                try? await Task.sleep(for: duration)
                if !Task.isCancelled && message == current {
                    message = nil
                }
            }
    }
}

extension View {
    func lcToast(message: Binding<String?>, duration: Duration = .seconds(2.2)) -> some View {
        modifier(LCToastModifier(message: message, duration: duration))
    }

    func lcResultToast(payload: Binding<LCResultBannerPayload?>) -> some View {
        modifier(LCResultToastModifier(payload: payload))
    }
}
