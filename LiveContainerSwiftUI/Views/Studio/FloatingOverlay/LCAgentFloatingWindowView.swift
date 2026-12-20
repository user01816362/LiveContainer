//
//  LCAgentFloatingWindowView.swift
//  LiveContainerSwiftUI
//
//  Scalable floating window and full-screen overlay presentation for LCAgentFloatingOverlayView.
//

import SwiftUI
import UIKit

extension LCAgentFloatingOverlayView {

    // MARK: - Modes 2 & 3: Scalable Floating Window ↔ True Full Screen

    func expandedOverlayContainer(
        in geo: GeometryProxy,
        safeTop: CGFloat,
        safeBottom: CGFloat,
        safeLeading: CGFloat,
        safeTrailing: CGFloat
    ) -> some View {
        let isFullScreen = overlayManager.mode == .fullscreen

        // Safe usable region inside window safe area
        let safeW = max(300, geo.size.width - safeLeading - safeTrailing)
        let safeH = max(300, geo.size.height - safeTop - safeBottom)
        let maxFloatingW = max(300, safeW - 16)
        let maxFloatingH = max(300, safeH - 16)
        let minFloatingW = min(300, maxFloatingW)
        let minFloatingH = min(300, maxFloatingH)

        let defaultW = min(max(safeW - 20, minFloatingW), min(384, maxFloatingW))
        let defaultH = min(max(safeH * 0.56, 360), min(560, maxFloatingH))
        let defaultSize = CGSize(
            width: min(max(defaultW, minFloatingW), maxFloatingW),
            height: min(max(defaultH, minFloatingH), maxFloatingH)
        )

        let savedOrDefaultSize = overlayManager.savedFloatingSize ?? defaultSize
        let baseFloatingSize = CGSize(
            width: min(max(savedOrDefaultSize.width, minFloatingW), maxFloatingW),
            height: min(max(savedOrDefaultSize.height, minFloatingH), maxFloatingH)
        )

        let liveFloatingSize = CGSize(
            width: min(max(baseFloatingSize.width + floatingResizeDelta.width, minFloatingW), maxFloatingW),
            height: min(max(baseFloatingSize.height + floatingResizeDelta.height, minFloatingH), maxFloatingH)
        )

        let actualResizeDW = liveFloatingSize.width - baseFloatingSize.width
        let actualResizeDH = liveFloatingSize.height - baseFloatingSize.height

        let defaultFloatingCenter = CGPoint(
            x: safeLeading + safeW * 0.5,
            y: geo.size.height - safeBottom - 10 - baseFloatingSize.height * 0.5
        )
        let baseFloatingCenter = overlayManager.savedFloatingCenter ?? defaultFloatingCenter

        let minCenterX = safeLeading + 10 + liveFloatingSize.width * 0.5
        let maxCenterX = max(minCenterX, geo.size.width - safeTrailing - 10 - liveFloatingSize.width * 0.5)
        let minCenterY = safeTop + 10 + liveFloatingSize.height * 0.5
        let maxCenterY = max(minCenterY, geo.size.height - safeBottom - 10 - liveFloatingSize.height * 0.5)

        let rawCenterX = baseFloatingCenter.x + floatingDragTranslation.width + actualResizeDW * 0.5
        let rawCenterY = baseFloatingCenter.y + floatingDragTranslation.height + actualResizeDH * 0.5
        let clampedCenterX = min(max(rawCenterX, minCenterX), maxCenterX)
        let clampedCenterY = min(max(rawCenterY, minCenterY), maxCenterY)

        let targetWidth = isFullScreen ? geo.size.width : liveFloatingSize.width
        let targetHeight = isFullScreen ? geo.size.height : liveFloatingSize.height
        let targetCenterX = isFullScreen ? geo.size.width * 0.5 : clampedCenterX
        let targetCenterY = isFullScreen ? geo.size.height * 0.5 : clampedCenterY
        let cornerRadius: CGFloat = isFullScreen ? 0 : 28

        let headerDragGesture = DragGesture(
            minimumDistance: isFullScreen ? 10_000 : 6,
            coordinateSpace: .named(Self.overlayCoordinateSpaceName)
        )
        .updating($floatingDragTranslation) { value, state, _ in
            guard !isFullScreen else { return }
            state = value.translation
        }
        .onEnded { value in
            guard !isFullScreen else { return }
            let projectedDX = value.translation.width
                + (value.predictedEndTranslation.width - value.translation.width) * 0.25
            let projectedDY = value.translation.height
                + (value.predictedEndTranslation.height - value.translation.height) * 0.25
            let finalMinX = safeLeading + 10 + baseFloatingSize.width * 0.5
            let finalMaxX = max(finalMinX, geo.size.width - safeTrailing - 10 - baseFloatingSize.width * 0.5)
            let finalMinY = safeTop + 10 + baseFloatingSize.height * 0.5
            let finalMaxY = max(finalMinY, geo.size.height - safeBottom - 10 - baseFloatingSize.height * 0.5)
            let finalX = min(max(baseFloatingCenter.x + projectedDX, finalMinX), finalMaxX)
            let finalY = min(max(baseFloatingCenter.y + projectedDY, finalMinY), finalMaxY)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                overlayManager.savedFloatingSize = baseFloatingSize
                overlayManager.savedFloatingCenter = CGPoint(x: finalX, y: finalY)
            }
        }

        let cornerResizeGesture = DragGesture(
            minimumDistance: 4,
            coordinateSpace: .named(Self.overlayCoordinateSpaceName)
        )
        .updating($floatingResizeDelta) { value, state, _ in
            state = value.translation
        }
        .onEnded { value in
            let finalSize = CGSize(
                width: min(max(baseFloatingSize.width + value.translation.width, minFloatingW), maxFloatingW),
                height: min(max(baseFloatingSize.height + value.translation.height, minFloatingH), maxFloatingH)
            )
            let finalDW = finalSize.width - baseFloatingSize.width
            let finalDH = finalSize.height - baseFloatingSize.height
            let finalMinX = safeLeading + 10 + finalSize.width * 0.5
            let finalMaxX = max(finalMinX, geo.size.width - safeTrailing - 10 - finalSize.width * 0.5)
            let finalMinY = safeTop + 10 + finalSize.height * 0.5
            let finalMaxY = max(finalMinY, geo.size.height - safeBottom - 10 - finalSize.height * 0.5)
            let finalCenterX = min(max(baseFloatingCenter.x + finalDW * 0.5, finalMinX), finalMaxX)
            let finalCenterY = min(max(baseFloatingCenter.y + finalDH * 0.5, finalMinY), finalMaxY)
            overlayManager.savedFloatingSize = finalSize
            overlayManager.savedFloatingCenter = CGPoint(x: finalCenterX, y: finalCenterY)
        }

        return VStack(spacing: 0) {
            // Top Header (Draggable grabber + title in Floating mode; clean safe-area header in Full Screen)
            VStack(spacing: 4) {
                if !isFullScreen {
                    Capsule()
                        .fill(Color.secondary.opacity(0.45))
                        .frame(width: 38, height: 4.5)
                        .padding(.top, 8)
                        .padding(.bottom, 2)
                }

                expandedCardHeader
                    .padding(.horizontal, 12)
                    .padding(.top, isFullScreen ? 6 : 0)
                    .padding(.bottom, 6)
            }
            .contentShape(Rectangle())
            .gesture(headerDragGesture)

            Divider()
                .opacity(0.22)

            // Embedded Live Agent Chat (preserved identity across Floating ↔ Full Screen)
            LCAgentChatView(
                onOpenFileInIDE: { filePath in
                    overlayManager.setMode(.minimized)
                    sharedModel.openBuilder(
                        tab: .editor,
                        projectId: agentManager.activeProjectId,
                        filePath: filePath
                    )
                },
                onOpenDump: { _ in
                    overlayManager.setMode(.minimized)
                    sharedModel.openStudio(section: .dumps)
                },
                presentationMode: .floatingOverlay
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.top, isFullScreen ? safeTop : 0)
        .padding(.bottom, isFullScreen ? safeBottom : 0)
        .padding(.leading, isFullScreen ? safeLeading : 0)
        .padding(.trailing, isFullScreen ? safeTrailing : 0)
        .frame(width: targetWidth, height: targetHeight)
        .background {
            if isFullScreen {
                Color(uiColor: .systemBackground)
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.clear)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay {
            if !isFullScreen {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        status.hasPendingQuestions
                            ? Color.orange.opacity(0.65)
                            : (agentManager.isIncognito ? Color.indigo.opacity(0.55) : Color.white.opacity(0.18)),
                        lineWidth: (status.hasPendingQuestions || agentManager.isIncognito) ? 1.5 : 0.75
                    )
                    .opacity(appearsActive ? 1.0 : 0.5)
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !isFullScreen {
                FloatingResizeCornerHandle(isActive: isResizingFloating)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .gesture(cornerResizeGesture)
                    .accessibilityLabel("Resize Floating Agent Window")
                    .accessibilityHint("Drag to scale window width and height")
            }
        }
        .shadow(
            color: isFullScreen ? .clear : Color.black.opacity(appearsActive ? 0.28 : 0.12),
            radius: isFullScreen ? 0 : (appearsActive ? 22 : 12),
            y: isFullScreen ? 0 : (appearsActive ? 8 : 4)
        )
        .animation(.easeInOut(duration: 0.2), value: appearsActive)
        .onGeometryChange(for: CGRect.self) { proxy in
            proxy.frame(in: .global)
        } action: { frame in
            if overlayManager.mode == .fullscreen {
                overlayManager.updateInteractiveFrame(frame, for: .fullscreen)
            } else if overlayManager.mode == .floating {
                overlayManager.updateInteractiveFrame(frame, for: .floating)
            }
        }
        .position(x: targetCenterX, y: targetCenterY)
    }

    private var expandedCardHeader: some View {
        let isFullScreen = overlayManager.mode == .fullscreen

        return GlassEffectContainer(spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    if agentManager.isIncognito {
                        LCAgentIncognitoHatIcon(size: 16)
                            .foregroundStyle(.indigo)
                    } else {
                        Circle()
                            .fill(headerStatusColor)
                            .frame(width: 8, height: 8)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(agentManager.isIncognito ? "AI Agent · Incognito" : "AI Agent")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(compactHeaderSubtitle)
                            .font(.caption2)
                            .foregroundStyle(
                                status.hasPendingQuestions
                                    ? Color.orange
                                    : (agentManager.isIncognito ? Color.indigo : Color.secondary)
                            )
                            .lineLimit(1)
                    }
                }
                .layoutPriority(0)

                Spacer(minLength: 4)

                // 4 Official Controls: Menu, Full Screen ↔ Floating, Minimize to Pill, Close
                HStack(spacing: 0) {
                    Menu {
                        Button("Agent Settings", systemImage: "gearshape") {
                            overlayManager.acquireKeyWindowForInput()
                            showSettingsSheet = true
                        }
                        if activeDebugManager != nil {
                            Button("Debug Inspector", systemImage: "waveform.path.ecg") {
                                overlayManager.acquireKeyWindowForInput()
                                showInspectorSheet = true
                            }
                        }
                        Button("Open Studio Hub", systemImage: "square.stack") {
                            overlayManager.openFullStudio()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.medium))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Agent Options")

                    Button {
                        overlayManager.toggleFullScreen()
                    } label: {
                        Image(systemName: isFullScreen
                              ? "arrow.down.right.and.arrow.up.left"
                              : "arrow.up.left.and.arrow.down.right")
                            .font(.callout.weight(.medium))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(isFullScreen ? "Floating Window" : "Full Screen")

                    Button {
                        overlayManager.setMode(.minimized)
                    } label: {
                        Image(systemName: "minus")
                            .font(.body.weight(.semibold))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Minimize to Pill")

                    Button {
                        closeFloatingModeCompletely()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.semibold))
                            .frame(minWidth: 40, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Close Agent")
                }
                .foregroundStyle(.primary)
                .glassEffect(.regular.interactive(), in: .capsule)
                .fixedSize()
            }
        }
    }
}

// MARK: - Floating Window Bottom-Trailing Resize Grip

private struct FloatingResizeCornerHandle: View {
    let isActive: Bool

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Color.clear
            Canvas { context, size in
                let color = isActive ? Color.accentColor : Color.secondary.opacity(0.55)
                let style = StrokeStyle(lineWidth: 2, lineCap: .round)

                var outer = Path()
                outer.move(to: CGPoint(x: size.width - 14, y: size.height - 6))
                outer.addLine(to: CGPoint(x: size.width - 6, y: size.height - 14))
                context.stroke(outer, with: .color(color), style: style)

                var inner = Path()
                inner.move(to: CGPoint(x: size.width - 9, y: size.height - 6))
                inner.addLine(to: CGPoint(x: size.width - 6, y: size.height - 9))
                context.stroke(inner, with: .color(color), style: style)
            }
            .frame(width: 24, height: 24)
            .padding(6)
        }
    }
}
