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

/// Unified top-bar toolbar icon button with optional busy spinner, consistent
/// status dot cutout ring, and Large Content Viewer accessibility support.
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
                                .overlay {
                                    Circle()
                                        .strokeBorder(Color(uiColor: .systemBackground), lineWidth: 1)
                                }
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
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .glassEffect(.regular, in: Capsule())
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
}
