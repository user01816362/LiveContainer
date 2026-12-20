//
//  LCSelfSignerTopBarButton.swift
//  LiveContainerSwiftUI
//

import SwiftUI

/// Compact top-bar Account & Self-Signer trigger button placed in `.topBarLeading`.
/// Reads `LCSelfSignerManager.shared.health` directly so the enclosing app list
/// does not invalidate when signer health changes.
struct LCSelfSignerTopBarButton: View {
    let action: () -> Void
    private let signerManager = LCSelfSignerManager.shared

    var body: some View {
        let health = signerManager.health
        let title = accessibilityTitle(for: health)
        LCTopBarStatusButton(
            systemImage: "person.crop.circle",
            badgeColor: dotColor(for: health),
            accessibilityLabelText: title,
            accessibilityHintText: "Opens Account & Self-Signer Hub to refresh LiveContainer, manage certificates, and sideload apps.",
            largeContentTitle: title,
            action: action
        )
    }

    private func dotColor(for health: LCSelfSignerHealth) -> Color {
        switch health {
        case .ready:
            return .green
        case .attention:
            return .orange
        case .expiredOrError:
            return .red
        case .unconfigured:
            return .secondary
        }
    }

    private func accessibilityTitle(for health: LCSelfSignerHealth) -> String {
        switch health {
        case .ready:
            return "Account & Self-Signer — Ready"
        case .attention:
            return "Account & Self-Signer — Attention Needed"
        case .expiredOrError:
            return "Account & Self-Signer — Action Required"
        case .unconfigured:
            return "Account & Self-Signer — Not Signed In"
        }
    }
}
