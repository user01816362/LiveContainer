//
//  LCAgentGenerativeUIBlockView.swift
//  LiveContainerSwiftUI
//
//  Generative UI JSON renderer for AI ```ui / ```json-ui / ```jsonui blocks,
//  turning structured specs into native iOS 27 Liquid Glass cards with @3x PNG
//  export.
//

import SwiftUI

// MARK: - Generative UI Block View

struct LCAgentGenerativeUIBlockView: View {
    let rawJSON: String
    let isClosed: Bool

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var toggledStepStates: [String: LCAgentGenerativeUISpec.StepStatus] = [:]

    var body: some View {
        let parsed = LCAgentGenerativeUISpec.parse(from: rawJSON)

        if let spec = parsed {
            LCAgentRichBlockCard(
                badge: spec.badge ?? "UI CARD",
                badgeIcon: "rectangle.3.group.fill",
                badgeTint: .indigo,
                title: spec.title,
                subtitle: spec.subtitle,
                rawLanguage: "json",
                rawSource: rawJSON,
                isClosed: isClosed,
                exportFilename: spec.title ?? "ui-card",
                syncImageProvider: {
                    LCAgentPNGExportHelper.renderPNG(
                        makeExportSnapshot(spec: spec),
                        width: 390,
                        colorScheme: colorScheme
                    )
                },
                previewContent: {
                    LCAgentGenerativeUIComponentsStack(
                        components: spec.components,
                        toggledStepStates: toggledStepStates,
                        isInteractive: true,
                        useSingleColumnStats: dynamicTypeSize.isAccessibilitySize,
                        onToggleStep: { step in
                            let current = toggledStepStates[step.id] ?? step.status
                            toggledStepStates[step.id] = (current == .done) ? .pending : .done
                        }
                    )
                }
            )
        } else if !isClosed {
            LCAgentRichStreamingCard(
                badge: "UI CARD",
                systemImage: "rectangle.3.group.fill",
                statusText: "Composing interactive card…",
                tint: .indigo
            )
        } else {
            LCAgentCodeBlockView(language: "ui", code: rawJSON, isClosed: isClosed)
        }
    }

    private func makeExportSnapshot(spec: LCAgentGenerativeUISpec) -> some View {
        LCAgentRichExportCard(
            title: spec.title,
            subtitle: spec.subtitle,
            badge: spec.badge ?? "UI CARD",
            badgeIcon: "rectangle.3.group.fill",
            badgeTint: .indigo
        ) {
            LCAgentGenerativeUIComponentsStack(
                components: spec.components,
                toggledStepStates: toggledStepStates,
                isInteractive: false,
                useSingleColumnStats: false,
                onToggleStep: { _ in }
            )
        }
    }
}
