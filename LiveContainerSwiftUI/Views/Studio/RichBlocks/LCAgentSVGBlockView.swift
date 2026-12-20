//
//  LCAgentSVGBlockView.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift native CoreGraphics / SwiftUI Canvas SVG renderer for AI ```svg
//  blocks with canvas background toggle, fullscreen zoom sheet, and @3x PNG
//  copy/share export.
//

import CoreGraphics
import Foundation
import SwiftUI

// MARK: - SwiftUI Canvas Renderer

private struct LCAgentSVGCanvasView: View {
    let document: LCAgentSVGDocument
    let currentColor: Color

    var body: some View {
        Canvas(opaque: false, colorMode: .nonLinear, rendersAsynchronously: false) { context, size in
            guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
            let vb = document.viewBox
            guard vb.minX.isFinite, vb.minY.isFinite,
                  vb.width.isFinite, vb.height.isFinite,
                  vb.width > 1e-4, vb.height > 1e-4 else { return }

            let scaleX = size.width / vb.width
            let scaleY = size.height / vb.height
            let fitScale = min(scaleX, scaleY)
            guard fitScale.isFinite, fitScale > 0 else { return }

            let drawnWidth = vb.width * fitScale
            let drawnHeight = vb.height * fitScale
            let offsetX = (size.width - drawnWidth) / 2.0
            let offsetY = (size.height - drawnHeight) / 2.0
            guard offsetX.isFinite, offsetY.isFinite else { return }

            context.translateBy(x: offsetX, y: offsetY)
            context.scaleBy(x: fitScale, y: fitScale)
            context.translateBy(x: -vb.minX, y: -vb.minY)

            var baseStyle = LCAgentSVGStyle()
            baseStyle.fill = .color(LCAgentRGBA(r: 0, g: 0, b: 0, a: 1))
            baseStyle.stroke = LCAgentSVGPaint.none
            baseStyle.strokeWidth = 1.0
            let rootEffective = document.rootStyle.merged(with: baseStyle)

            for node in document.nodes {
                drawNode(node, in: &context, inherited: rootEffective, depth: 0)
            }
        }
    }

    private func drawNode(
        _ node: LCAgentSVGNode,
        in context: inout GraphicsContext,
        inherited: LCAgentSVGStyle,
        depth: Int
    ) {
        guard depth < LCAgentSVGParser.maxGroupDepth else { return }

        switch node {
        case .group(let children, let style, let transform):
            let effective = style.merged(with: inherited)
            let safeOpacity = effective.opacity.isFinite ? max(0, min(1, effective.opacity)) : 1.0
            context.drawLayer { layer in
                layer.opacity = safeOpacity
                if transform.isValid {
                    layer.concatenate(transform.cgAffineTransform)
                }
                var childInherited = effective
                childInherited.opacity = 1.0
                for child in children {
                    drawNode(child, in: &layer, inherited: childInherited, depth: depth + 1)
                }
            }

        case .path(let commands, let style, let transform):
            var cgPath = Path()
            for cmd in commands.prefix(LCAgentSVGParser.maxPathCommands) {
                switch cmd {
                case .moveTo(let pt):
                    guard LCAgentSVGParser.isValidPoint(pt) else { continue }
                    cgPath.move(to: pt)
                case .lineTo(let pt):
                    guard LCAgentSVGParser.isValidPoint(pt) else { continue }
                    cgPath.addLine(to: pt)
                case .quadTo(let ctrl, let to):
                    guard LCAgentSVGParser.isValidPoint(ctrl), LCAgentSVGParser.isValidPoint(to) else { continue }
                    cgPath.addQuadCurve(to: to, control: ctrl)
                case .cubicTo(let c1, let c2, let to):
                    guard LCAgentSVGParser.isValidPoint(c1), LCAgentSVGParser.isValidPoint(c2), LCAgentSVGParser.isValidPoint(to) else { continue }
                    cgPath.addCurve(to: to, control1: c1, control2: c2)
                case .close:
                    cgPath.closeSubpath()
                }
            }
            paintPath(cgPath, style: style.merged(with: inherited), transform: transform, in: &context)

        case .rect(let x, let y, let width, let height, let rx, let ry, let style, let transform):
            guard LCAgentSVGParser.isValidPoint(CGPoint(x: x, y: y)),
                  LCAgentSVGParser.isValidCoord(width), LCAgentSVGParser.isValidCoord(height),
                  width > 0, height > 0 else { return }
            let safeRx = rx.isFinite ? min(width / 2, max(0, rx)) : 0
            let safeRy = ry.isFinite ? min(height / 2, max(0, ry)) : 0
            let rect = CGRect(x: x, y: y, width: width, height: height)
            let cgPath: Path
            if safeRx > 0 || safeRy > 0 {
                cgPath = Path(roundedRect: rect, cornerSize: CGSize(width: safeRx, height: safeRy))
            } else {
                cgPath = Path(rect)
            }
            paintPath(cgPath, style: style.merged(with: inherited), transform: transform, in: &context)

        case .circle(let cx, let cy, let r, let style, let transform):
            guard LCAgentSVGParser.isValidPoint(CGPoint(x: cx, y: cy)),
                  LCAgentSVGParser.isValidCoord(r), r > 0 else { return }
            let cgPath = Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
            paintPath(cgPath, style: style.merged(with: inherited), transform: transform, in: &context)

        case .ellipse(let cx, let cy, let rx, let ry, let style, let transform):
            guard LCAgentSVGParser.isValidPoint(CGPoint(x: cx, y: cy)),
                  LCAgentSVGParser.isValidCoord(rx), LCAgentSVGParser.isValidCoord(ry),
                  rx > 0, ry > 0 else { return }
            let cgPath = Path(ellipseIn: CGRect(x: cx - rx, y: cy - ry, width: rx * 2, height: ry * 2))
            paintPath(cgPath, style: style.merged(with: inherited), transform: transform, in: &context)

        case .line(let x1, let y1, let x2, let y2, let style, let transform):
            let p1 = CGPoint(x: x1, y: y1)
            let p2 = CGPoint(x: x2, y: y2)
            guard LCAgentSVGParser.isValidPoint(p1), LCAgentSVGParser.isValidPoint(p2) else { return }
            var cgPath = Path()
            cgPath.move(to: p1)
            cgPath.addLine(to: p2)
            var merged = style.merged(with: inherited)
            merged.fill = LCAgentSVGPaint.none
            paintPath(cgPath, style: merged, transform: transform, in: &context)

        case .polyline(let points, let closed, let style, let transform):
            let validPoints = points.filter { LCAgentSVGParser.isValidPoint($0) }
            guard let first = validPoints.first, validPoints.count >= 2 else { return }
            var cgPath = Path()
            cgPath.move(to: first)
            for pt in validPoints.dropFirst() {
                cgPath.addLine(to: pt)
            }
            if closed {
                cgPath.closeSubpath()
            }
            paintPath(cgPath, style: style.merged(with: inherited), transform: transform, in: &context)

        case .text(let x, let y, let content, let style, let transform):
            guard LCAgentSVGParser.isValidPoint(CGPoint(x: x, y: y)) else { return }
            let effective = style.merged(with: inherited)
            let fillColor = resolvePaint(effective.fill, opacity: (effective.fillOpacity ?? 1.0) * effective.opacity)
            guard let fillColor else { return }
            let rawFontSize = effective.fontSize ?? 14
            let fontSize = rawFontSize.isFinite ? max(1, min(512, rawFontSize)) : 14
            let weight: Font.Weight = (effective.fontWeightBold ?? false) ? .bold : .regular
            let resolved = context.resolve(
                Text(content)
                    .font(.system(size: fontSize, weight: weight))
                    .foregroundStyle(fillColor)
            )
            let measured = resolved.measure(in: CGSize(width: 2000, height: 400))
            let anchorX: CGFloat
            switch effective.textAnchor ?? .start {
            case .start: anchorX = x
            case .middle: anchorX = x - measured.width / 2.0
            case .end: anchorX = x - measured.width
            }
            // SVG text y is the baseline (~0.82 of line height from top).
            let topY = y - measured.height * 0.78
            let drawOrigin = CGPoint(x: anchorX, y: topY)
            guard LCAgentSVGParser.isValidPoint(drawOrigin) else { return }

            context.drawLayer { layer in
                if transform.isValid {
                    layer.concatenate(transform.cgAffineTransform)
                }
                layer.draw(resolved, at: drawOrigin, anchor: .topLeading)
            }
        }
    }

    private func paintPath(
        _ path: Path,
        style: LCAgentSVGStyle,
        transform: LCAgentSVGTransformMatrix,
        in context: inout GraphicsContext
    ) {
        let fillColor = resolvePaint(style.fill, opacity: (style.fillOpacity ?? 1.0) * style.opacity)
        let strokeColor = resolvePaint(style.stroke, opacity: (style.strokeOpacity ?? 1.0) * style.opacity)
        guard fillColor != nil || strokeColor != nil else { return }

        context.drawLayer { layer in
            if transform.isValid {
                layer.concatenate(transform.cgAffineTransform)
            }

            if let fillColor {
                let fillStyle = FillStyle(eoFill: style.fillRuleEvenOdd ?? false, antialiased: true)
                layer.fill(path, with: .color(fillColor), style: fillStyle)
            }

            if let strokeColor, let rawStrokeWidth = style.strokeWidth, rawStrokeWidth.isFinite, rawStrokeWidth > 0 {
                let clampedStrokeWidth = min(500, rawStrokeWidth)
                let safeDash: [CGFloat]
                if let rawDash = style.strokeDashArray {
                    let filtered = Array(rawDash.filter { $0.isFinite && $0 >= 0 && $0 <= 10_000 }.prefix(LCAgentSVGParser.maxDashArrayCount))
                    safeDash = filtered.contains(where: { $0 > 0 }) ? filtered : []
                } else {
                    safeDash = []
                }
                let strokeStyle = StrokeStyle(
                    lineWidth: CGFloat(clampedStrokeWidth),
                    lineCap: (style.strokeLineCap ?? .butt).cgLineCap,
                    lineJoin: (style.strokeLineJoin ?? .miter).cgLineJoin,
                    dash: safeDash
                )
                layer.stroke(path, with: .color(strokeColor), style: strokeStyle)
            }
        }
    }

    private func resolvePaint(_ paint: LCAgentSVGPaint?, opacity: Double) -> Color? {
        guard let paint, opacity.isFinite else { return nil }
        let clampedAlpha = max(0, min(1, opacity))
        guard clampedAlpha > 0 else { return nil }
        switch paint {
        case .none:
            return nil
        case .currentColor:
            return currentColor.opacity(clampedAlpha)
        case .color(let rgba):
            return rgba.withAlpha(clampedAlpha).swiftUIColor
        }
    }
}

// MARK: - Subtle Checkerboard Canvas Backdrop

private enum LCAgentSVGCanvasBackdrop: CaseIterable {
    case checker
    case light
    case dark

    var next: LCAgentSVGCanvasBackdrop {
        switch self {
        case .checker: return .light
        case .light: return .dark
        case .dark: return .checker
        }
    }

    var icon: String {
        switch self {
        case .checker: return "checkerboard.rectangle"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .checker: return "Switch SVG background to light"
        case .light: return "Switch SVG background to dark"
        case .dark: return "Switch SVG background to checkerboard"
        }
    }
}

private struct LCAgentSVGCheckerBackdropView: View {
    let backdrop: LCAgentSVGCanvasBackdrop
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        switch backdrop {
        case .light:
            Color.white
        case .dark:
            Color(red: 0.11, green: 0.12, blue: 0.14)
        case .checker:
            Canvas { context, size in
                guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
                let maxGridDim: CGFloat = 120
                let tile = max(12, ceil(max(size.width, size.height) / maxGridDim))
                guard tile.isFinite, tile > 0 else { return }

                let baseColor = colorScheme == .dark
                    ? Color(white: 0.16)
                    : Color(white: 0.96)
                let altColor = colorScheme == .dark
                    ? Color(white: 0.21)
                    : Color(white: 0.90)

                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(baseColor))

                let rawCols = ceil(size.width / tile)
                let rawRows = ceil(size.height / tile)
                guard rawCols.isFinite, rawRows.isFinite else { return }
                let cols = Int(max(0, min(120, rawCols)))
                let rows = Int(max(0, min(120, rawRows)))
                for r in 0..<rows {
                    for c in 0..<cols where (r + c).isMultiple(of: 2) {
                        let rect = CGRect(x: CGFloat(c) * tile, y: CGFloat(r) * tile, width: tile, height: tile)
                        context.fill(Path(rect), with: .color(altColor))
                    }
                }
            }
        }
    }
}

// MARK: - SVG Block View

struct LCAgentSVGBlockView: View {
    let svgSource: String
    let isClosed: Bool

    @Environment(\.colorScheme) private var colorScheme
    @State private var backdrop: LCAgentSVGCanvasBackdrop = .checker
    @State private var showFullscreenSheet = false

    var body: some View {
        if svgSource.utf8.count > LCAgentSVGParser.maxSourceUTF8Bytes {
            oversizedFallbackCard
        } else {
            let document = LCAgentSVGParser.parse(svgSource)

            if let document {
                let aspect = max(0.35, min(3.2, document.intrinsicSize.width / max(1, document.intrinsicSize.height)))
                let currentColor: Color = backdrop == .dark ? .white : (backdrop == .light ? .black : .primary)
                let dimensionsLabel = "\(Int(document.intrinsicSize.width.rounded()))×\(Int(document.intrinsicSize.height.rounded()))"

                LCAgentRichBlockCard(
                    badge: "SVG",
                    badgeIcon: "scribble.variable",
                    badgeTint: .purple,
                    title: document.title,
                    subtitle: document.title == nil ? dimensionsLabel : nil,
                    rawLanguage: "svg",
                    rawSource: svgSource,
                    isClosed: isClosed,
                    exportFilename: document.title ?? "vector-graphic",
                    syncImageProvider: {
                        LCAgentPNGExportHelper.renderPNG(
                            makeExportSnapshot(document: document),
                            width: 390,
                            colorScheme: colorScheme
                        )
                    },
                    extraControls: {
                        LCAgentRichIconButton(
                            systemImage: backdrop.icon,
                            accessibilityLabel: backdrop.accessibilityLabel
                        ) {
                            backdrop = backdrop.next
                        }

                        LCAgentRichIconButton(
                            systemImage: "arrow.up.left.and.arrow.down.right",
                            accessibilityLabel: "Open fullscreen SVG preview"
                        ) {
                            showFullscreenSheet = true
                        }
                    },
                    previewContent: {
                        Button {
                            showFullscreenSheet = true
                        } label: {
                            ZStack {
                                LCAgentSVGCheckerBackdropView(backdrop: backdrop)
                                LCAgentSVGCanvasView(document: document, currentColor: currentColor)
                                    .padding(14)
                            }
                            .aspectRatio(aspect, contentMode: .fit)
                            .frame(maxWidth: .infinity)
                            .frame(minHeight: 140, maxHeight: 280)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(document.title ?? "Rendered SVG graphic")
                        .accessibilityHint("Opens fullscreen zoomable SVG preview.")
                    }
                )
                .sheet(isPresented: $showFullscreenSheet) {
                    LCAgentSVGFullscreenSheet(
                        document: document,
                        initialBackdrop: backdrop
                    )
                }
            } else if !isClosed {
                LCAgentRichStreamingCard(
                    badge: "SVG",
                    systemImage: "scribble.variable",
                    statusText: "Drawing vector graphic…",
                    tint: .purple
                )
            } else {
                LCAgentCodeBlockView(language: "svg", code: svgSource, isClosed: isClosed)
            }
        }
    }

    private var oversizedFallbackCard: some View {
        let sizeKB = max(1, (svgSource.utf8.count + 1_023) / 1_024)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                LCStatusPill(text: "SVG", systemImage: "scribble.variable", tint: .purple)
                Spacer(minLength: 4)
                Text("\(sizeKB) KB")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                Text("SVG exceeds the 256 KB rendering limit and was skipped to protect memory.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .lcRichCardSurface()
    }

    private func makeExportSnapshot(document: LCAgentSVGDocument) -> some View {
        let aspect = max(0.35, min(3.2, document.intrinsicSize.width / max(1, document.intrinsicSize.height)))
        let currentColor: Color = backdrop == .dark ? .white : (backdrop == .light ? .black : .primary)
        let exportBG: Color = backdrop == .dark ? Color(red: 0.11, green: 0.12, blue: 0.14) : Color.white

        return LCAgentSVGCanvasView(document: document, currentColor: currentColor)
            .padding(20)
            .aspectRatio(aspect, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .background(exportBG)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(8)
            .background(exportBG)
    }
}

// MARK: - Fullscreen Zoomable SVG Preview Sheet

private struct LCAgentSVGFullscreenSheet: View {
    let document: LCAgentSVGDocument
    @State private var backdrop: LCAgentSVGCanvasBackdrop
    @State private var zoomScale: CGFloat = 1.0
    @State private var gestureZoom: CGFloat = 1.0
    @State private var copiedPNG = false
    @State private var copyTick = 0
    @State private var shareItem: LCAgentPNGShareItem? = nil
    @State private var activeShareURL: URL? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    init(document: LCAgentSVGDocument, initialBackdrop: LCAgentSVGCanvasBackdrop) {
        self.document = document
        _backdrop = State(initialValue: initialBackdrop)
    }

    var body: some View {
        let effectiveScale = max(0.5, min(5.0, zoomScale * gestureZoom))
        let currentColor: Color = backdrop == .dark ? .white : (backdrop == .light ? .black : .primary)

        NavigationStack {
            ZStack {
                LCAgentSVGCheckerBackdropView(backdrop: backdrop)
                    .ignoresSafeArea()

                ScrollView([.horizontal, .vertical]) {
                    LCAgentSVGCanvasView(document: document, currentColor: currentColor)
                        .aspectRatio(document.intrinsicSize, contentMode: .fit)
                        .frame(width: 340 * effectiveScale, height: 340 * effectiveScale)
                        .padding(32)
                }
                .scrollIndicators(.hidden)
                .gesture(
                    MagnifyGesture()
                        .onChanged { value in
                            gestureZoom = value.magnification
                        }
                        .onEnded { value in
                            zoomScale = max(0.5, min(5.0, zoomScale * value.magnification))
                            gestureZoom = 1.0
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.snappy(duration: 0.22)) {
                        zoomScale = zoomScale > 1.2 ? 1.0 : 2.2
                    }
                }
            }
            .navigationTitle(document.title ?? "SVG Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        backdrop = backdrop.next
                    } label: {
                        Image(systemName: backdrop.icon)
                    }
                    .accessibilityLabel(backdrop.accessibilityLabel)

                    Button {
                        let clampedAspect = max(0.35, min(3.2, document.intrinsicSize.width / max(1, document.intrinsicSize.height)))
                        let exportBG: Color = backdrop == .dark ? Color(red: 0.11, green: 0.12, blue: 0.14) : Color.white
                        let snapshot = LCAgentSVGCanvasView(document: document, currentColor: currentColor)
                            .aspectRatio(clampedAspect, contentMode: .fit)
                            .padding(24)
                            .background(exportBG)
                        if LCAgentPNGExportHelper.copyPNG(snapshot, width: 420, colorScheme: colorScheme) {
                            copiedPNG = true
                            copyTick += 1
                        }
                    } label: {
                        Image(systemName: copiedPNG ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .sensoryFeedback(.success, trigger: copyTick)
                    .accessibilityLabel(copiedPNG ? "Copied 3x PNG" : "Copy as 3x PNG")

                    Button {
                        let clampedAspect = max(0.35, min(3.2, document.intrinsicSize.width / max(1, document.intrinsicSize.height)))
                        let exportBG: Color = backdrop == .dark ? Color(red: 0.11, green: 0.12, blue: 0.14) : Color.white
                        let snapshot = LCAgentSVGCanvasView(document: document, currentColor: currentColor)
                            .aspectRatio(clampedAspect, contentMode: .fit)
                            .padding(24)
                            .background(exportBG)
                        if let url = LCAgentPNGExportHelper.writeTempPNG(snapshot, filename: document.title ?? "vector-graphic", width: 420, colorScheme: colorScheme) {
                            activeShareURL = url
                            shareItem = LCAgentPNGShareItem(url: url)
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share as 3x PNG")
                }
            }
        }
        .sheet(item: $shareItem, onDismiss: {
            LCAgentPNGExportHelper.removeTempFile(at: activeShareURL)
            activeShareURL = nil
        }) { item in
            ActivityViewController(activityItems: [item.url])
                .presentationDetents([.medium, .large])
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copiedPNG = false
        }
    }
}
