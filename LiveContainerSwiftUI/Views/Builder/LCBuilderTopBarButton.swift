//
//  LCBuilderTopBarButton.swift
//  LiveContainerSwiftUI
//
//  Lightweight top-bar entry button for LiveContainer Builder, mirroring
//  `LCAgentTopBarButton` by observing `LCStudioBuildManager.shared` directly
//  so enclosing screens do not invalidate during build status updates.
//

import SwiftUI

@MainActor
struct LCBuilderTopBarButton: View {
    let action: () -> Void
    private let buildManager = LCStudioBuildManager.shared
    @State private var acknowledgedBuildId: UUID?

    private var unreadFinishedResult: LCStudioBuildResult? {
        guard !buildManager.isBuilding,
              let result = buildManager.buildHistory.first,
              result.id != acknowledgedBuildId else {
            return nil
        }
        return result
    }

    var body: some View {
        LCTopBarStatusButton(
            systemImage: "hammer",
            isBusy: buildManager.isBuilding,
            badgeColor: unreadFinishedResult.map { $0.succeeded ? Color.green : Color.red },
            accessibilityLabelText: accessibilityTitle,
            accessibilityHintText: "Opens LiveContainer Builder for on-device projects, code editing, and builds.",
            largeContentTitle: "Builder"
        ) {
            if let result = buildManager.buildHistory.first {
                acknowledgedBuildId = result.id
            }
            action()
        }
    }

    private var accessibilityTitle: String {
        if buildManager.isBuilding {
            let status = buildManager.buildStatus.trimmingCharacters(in: .whitespacesAndNewlines)
            return status.isEmpty ? "Builder — Building" : "Builder — \(status)"
        }
        if let unread = unreadFinishedResult {
            return unread.succeeded
                ? "Open Builder — Last build succeeded"
                : "Open Builder — Last build failed"
        }
        return "Open Builder"
    }
}
