//
//  LCLinuxTopBarButton.swift
//  LiveContainerSwiftUI
//
//  Lightweight top-bar entry button for the LiveContainer Linux Workspace,
//  observing `LCLinuxWorkspaceManager.shared` directly so enclosing screens
//  do not invalidate during runtime status updates.
//

import SwiftUI

@MainActor
struct LCLinuxTopBarButton: View {
    let action: () -> Void
    private let linuxManager = LCLinuxWorkspaceManager.shared

    private var isProvisioningOrBusy: Bool {
        if case .provisioning = linuxManager.runtimeState {
            return true
        }
        return linuxManager.isOperating
    }

    private var statusDotColor: Color? {
        switch linuxManager.runtimeState {
        case .running:
            return .green
        case .booting, .stopping:
            return .orange
        case .failed:
            return .red
        case .stopped, .provisioning:
            return nil
        }
    }

    var body: some View {
        Button(action: action) {
            Group {
                if isProvisioningOrBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "terminal")
                        .overlay(alignment: .topTrailing) {
                            if let dotColor = statusDotColor {
                                Circle()
                                    .fill(dotColor)
                                    .frame(width: 6, height: 6)
                                    .offset(x: 3, y: -3)
                                    .accessibilityHidden(true)
                            }
                        }
                }
            }
        }
        .accessibilityLabel(accessibilityTitle)
        .accessibilityHint("Opens LiveContainer Linux Workspace for terminal sessions, guest files, and Linux systems.")
        .accessibilityShowsLargeContentViewer {
            Label("Linux", systemImage: "terminal")
        }
    }

    private var accessibilityTitle: String {
        switch linuxManager.runtimeState {
        case .provisioning(let message, _):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Linux — Provisioning" : "Linux — \(trimmed)"
        case .booting(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Linux — Booting" : "Linux — \(trimmed)"
        case .running:
            if let name = linuxManager.activeContainer?.name {
                return "Open Linux — \(name) Running"
            }
            return "Open Linux — Running"
        case .stopping:
            return "Linux — Stopping"
        case .failed:
            return "Open Linux — Runtime Error"
        case .stopped:
            if let badge = linuxManager.topBarStatusBadge, !badge.isEmpty {
                return "Open Linux — \(badge)"
            }
            return "Open Linux"
        }
    }
}
