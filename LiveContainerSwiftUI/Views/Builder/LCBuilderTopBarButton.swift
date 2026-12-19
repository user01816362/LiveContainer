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
        Button {
            if let result = buildManager.buildHistory.first {
                acknowledgedBuildId = result.id
            }
            action()
        } label: {
            Group {
                if buildManager.isBuilding {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "hammer")
                        .overlay(alignment: .topTrailing) {
                            if let unread = unreadFinishedResult {
                                Circle()
                                    .fill(unread.succeeded ? Color.green : Color.red)
                                    .frame(width: 6, height: 6)
                                    .offset(x: 3, y: -3)
                                    .accessibilityHidden(true)
                            }
                        }
                }
            }
        }
        .accessibilityLabel(accessibilityTitle)
        .accessibilityHint("Opens LiveContainer Builder for on-device projects, code editing, and builds.")
        .accessibilityShowsLargeContentViewer {
            Label("Builder", systemImage: "hammer")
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
