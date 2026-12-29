//  LCLinuxProgressAlert.swift
//  LiveContainerSwiftUI
//
//  Debounced modal progress overlay for long Linux install/import/export work,
//  with a Cancel action that stops the operation at its next safe boundary.

import SwiftUI

struct LCLinuxProgressOverlay: ViewModifier {
    @State private var manager: LCLinuxWorkspaceManager
    @State private var visible = false

    init(manager: LCLinuxWorkspaceManager) {
        _manager = State(initialValue: manager)
    }

    func body(content: Content) -> some View {
        content
            .onChange(of: manager.isOperating) { _, operating in
                if operating {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(500))
                        guard !Task.isCancelled, manager.isOperating else { return }
                        visible = true
                    }
                } else {
                    visible = false
                }
            }
            .overlay {
                if visible {
                    LCLinuxProgressCard(
                        message: manager.statusMessage ?? "Working…",
                        fraction: manager.operationProgress,
                        onCancel: { manager.cancelCurrentOperation() }
                    )
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: visible)
    }
}

private struct LCLinuxProgressCard: View {
    let message: String
    let fraction: Double
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            ProgressView(value: min(max(fraction, 0), 1))
                .progressViewStyle(.linear)
            Text(message)
                .font(.subheadline)
                .multilineTextAlignment(.center)
            Button("Cancel", role: .cancel, action: onCancel)
                .buttonStyle(.bordered)
        }
        .padding(20)
        .frame(maxWidth: 320)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .shadow(radius: 12)
    }
}
