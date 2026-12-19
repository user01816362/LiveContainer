//
//  LCAgentSVGBlockView.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift native CoreGraphics / SwiftUI Canvas SVG renderer for AI ```svg
//  blocks (zero third-party dependencies, inspired by SwiftDraw) with full SVG
//  path commands (including elliptical arcs), transforms, CSS color & style
//  inheritance, canvas background toggle, fullscreen zoom sheet, and @3x PNG
//  copy/share export.
//

import CoreGraphics
import Foundation
import SwiftUI

// MARK: - SVG AST & Paint Types (Sendable)

nonisolated enum LCAgentSVGPaint: Equatable, Sendable {
    case none
    case currentColor
    case color(LCAgentRGBA)
}

nonisolated enum LCAgentSVGLineCap: Equatable, Sendable {
    case butt, round, square

    var cgLineCap: CGLineCap {
        switch self {
        case .butt: return .butt
        case .round: return .round
        case .square: return .square
        }
    }
}

nonisolated enum LCAgentSVGLineJoin: Equatable, Sendable {
    case miter, round, bevel

    var cgLineJoin: CGLineJoin {
        switch self {
        case .miter: return .miter
        case .round: return .round
        case .bevel: return .bevel
        }
    }
}

nonisolated enum LCAgentSVGTextAnchor: Equatable, Sendable {
    case start, middle, end
}

nonisolated struct LCAgentSVGStyle: Equatable, Sendable {
    var fill: LCAgentSVGPaint? = nil
    var fillOpacity: Double? = nil
    var fillRuleEvenOdd: Bool? = nil
    var stroke: LCAgentSVGPaint? = nil
    var strokeWidth: Double? = nil
    var strokeLineCap: LCAgentSVGLineCap? = nil
    var strokeLineJoin: LCAgentSVGLineJoin? = nil
    var strokeDashArray: [CGFloat]? = nil
    var strokeOpacity: Double? = nil
    var opacity: Double = 1.0
    var fontSize: CGFloat? = nil
    var fontWeightBold: Bool? = nil
    var textAnchor: LCAgentSVGTextAnchor? = nil

    func merged(with inherited: LCAgentSVGStyle) -> LCAgentSVGStyle {
        var result = inherited
        if let fill { result.fill = fill }
        if let fillOpacity { result.fillOpacity = fillOpacity }
        if let fillRuleEvenOdd { result.fillRuleEvenOdd = fillRuleEvenOdd }
        if let stroke { result.stroke = stroke }
        if let strokeWidth { result.strokeWidth = strokeWidth }
        if let strokeLineCap { result.strokeLineCap = strokeLineCap }
        if let strokeLineJoin { result.strokeLineJoin = strokeLineJoin }
        if let strokeDashArray { result.strokeDashArray = strokeDashArray }
        if let strokeOpacity { result.strokeOpacity = strokeOpacity }
        result.opacity = opacity.isFinite ? max(0, min(1, opacity)) : 1.0
        if let fontSize { result.fontSize = fontSize }
        if let fontWeightBold { result.fontWeightBold = fontWeightBold }
        if let textAnchor { result.textAnchor = textAnchor }
        return result
    }
}

nonisolated struct LCAgentSVGTransformMatrix: Equatable, Sendable {
    var a: CGFloat = 1
    var b: CGFloat = 0
    var c: CGFloat = 0
    var d: CGFloat = 1
    var tx: CGFloat = 0
    var ty: CGFloat = 0

    static let identity = LCAgentSVGTransformMatrix()

    var isValid: Bool {
        a.isFinite && b.isFinite && c.isFinite && d.isFinite && tx.isFinite && ty.isFinite
    }

    var cgAffineTransform: CGAffineTransform {
        guard isValid else { return .identity }
        return CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
    }

    init(a: CGFloat = 1, b: CGFloat = 0, c: CGFloat = 0, d: CGFloat = 1, tx: CGFloat = 0, ty: CGFloat = 0) {
        self.a = a
        self.b = b
        self.c = c
        self.d = d
        self.tx = tx
        self.ty = ty
    }

    init(_ t: CGAffineTransform) {
        self.a = t.a
        self.b = t.b
        self.c = t.c
        self.d = t.d
        self.tx = t.tx
        self.ty = t.ty
    }
}

nonisolated enum LCAgentSVGPathCommand: Equatable, Sendable {
    case moveTo(CGPoint)
    case lineTo(CGPoint)
    case quadTo(control: CGPoint, to: CGPoint)
    case cubicTo(control1: CGPoint, control2: CGPoint, to: CGPoint)
    case close
}

nonisolated indirect enum LCAgentSVGNode: Equatable, Sendable {
    case group(children: [LCAgentSVGNode], style: LCAgentSVGStyle, transform: LCAgentSVGTransformMatrix)
    case path(commands: [LCAgentSVGPathCommand], style: LCAgentSVGStyle, transform: LCAgentSVGTransformMatrix)
    case rect(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, rx: CGFloat, ry: CGFloat, style: LCAgentSVGStyle, transform: LCAgentSVGTransformMatrix)
    case circle(cx: CGFloat, cy: CGFloat, r: CGFloat, style: LCAgentSVGStyle, transform: LCAgentSVGTransformMatrix)
    case ellipse(cx: CGFloat, cy: CGFloat, rx: CGFloat, ry: CGFloat, style: LCAgentSVGStyle, transform: LCAgentSVGTransformMatrix)
    case line(x1: CGFloat, y1: CGFloat, x2: CGFloat, y2: CGFloat, style: LCAgentSVGStyle, transform: LCAgentSVGTransformMatrix)
    case polyline(points: [CGPoint], closed: Bool, style: LCAgentSVGStyle, transform: LCAgentSVGTransformMatrix)
    case text(x: CGFloat, y: CGFloat, content: String, style: LCAgentSVGStyle, transform: LCAgentSVGTransformMatrix)
}

nonisolated struct LCAgentSVGDocument: Equatable, Sendable {
    let viewBox: CGRect
    let title: String?
    let rootStyle: LCAgentSVGStyle
    let nodes: [LCAgentSVGNode]

    var intrinsicSize: CGSize {
        let w = viewBox.width.isFinite ? min(16_384, max(1, viewBox.width)) : 300
        let h = viewBox.height.isFinite ? min(16_384, max(1, viewBox.height)) : 150
        return CGSize(width: w, height: h)
    }
}

// MARK: - Pure-Swift SVG Parser (XMLParser + Path/Transform/Style Parsers)

nonisolated enum LCAgentSVGParser {
    static let maxSourceUTF8Bytes = 256_000
    static let maxPathDataUTF8Bytes = 128_000
    static let maxPathCommands = 4_000
    static let maxGroupDepth = 32
    static let maxTotalNodes = 1_500
    static let maxTextChars = 4_000
    static let maxDashArrayCount = 32
    static let maxViewBoxDimension: CGFloat = 16_384

    private nonisolated static let transformRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"([a-zA-Z]+)\s*\(([^)]*)\)"#
    )

    nonisolated static func isValidPoint(_ p: CGPoint) -> Bool {
        p.x.isFinite && p.y.isFinite && abs(p.x) < 1e7 && abs(p.y) < 1e7
    }

    nonisolated static func isValidCoord(_ v: CGFloat) -> Bool {
        v.isFinite && abs(v) < 1e7
    }

    nonisolated static func sanitizedViewBox(_ rect: CGRect) -> CGRect {
        let safeX = rect.origin.x.isFinite ? max(-1e6, min(1e6, rect.origin.x)) : 0
        let safeY = rect.origin.y.isFinite ? max(-1e6, min(1e6, rect.origin.y)) : 0
        let safeW = rect.width.isFinite ? max(1, min(maxViewBoxDimension, rect.width)) : 300
        let safeH = rect.height.isFinite ? max(1, min(maxViewBoxDimension, rect.height)) : 150
        return CGRect(x: safeX, y: safeY, width: safeW, height: safeH)
    }

    nonisolated static func parse(_ svgSource: String) -> LCAgentSVGDocument? {
        guard svgSource.utf8.count <= maxSourceUTF8Bytes else {
            return nil
        }
        let trimmed = svgSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("<svg"), trimmed.contains("</svg>"),
              let data = trimmed.data(using: .utf8) else {
            return nil
        }

        let delegate = LCAgentSVGXMLDelegate()
        let xmlParser = XMLParser(data: data)
        xmlParser.delegate = delegate
        xmlParser.shouldResolveExternalEntities = false
        guard xmlParser.parse(), delegate.didFindSVG else {
            return nil
        }

        let viewBox = sanitizedViewBox(delegate.resolvedViewBox)
        guard viewBox.width > 0, viewBox.height > 0, !delegate.rootChildren.isEmpty else {
            return nil
        }

        return LCAgentSVGDocument(
            viewBox: viewBox,
            title: delegate.documentTitle,
            rootStyle: delegate.rootStyle,
            nodes: delegate.rootChildren
        )
    }

    // MARK: Style & Attribute Parsing

    nonisolated static func parseStyleAndAttributes(_ rawAttributes: [String: String]) -> LCAgentSVGStyle {
        var mergedAttrs: [String: String] = [:]
        for (k, v) in rawAttributes {
            mergedAttrs[k.lowercased()] = v
        }

        // Inline style="key:val;..." overrides presentation XML attributes.
        if let inlineStyle = mergedAttrs["style"] {
            for decl in inlineStyle.split(separator: ";") {
                let parts = decl.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let val = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !key.isEmpty && !val.isEmpty {
                    mergedAttrs[key] = val
                }
            }
        }

        var style = LCAgentSVGStyle()

        if let rawFill = mergedAttrs["fill"] {
            style.fill = parsePaint(rawFill)
        }
        if let rawFillOpacity = mergedAttrs["fill-opacity"],
           let v = Double(rawFillOpacity.trimmingCharacters(in: .whitespaces)),
           v.isFinite {
            style.fillOpacity = max(0, min(1, v))
        }
        if let rawFillRule = mergedAttrs["fill-rule"]?.trimmingCharacters(in: .whitespaces).lowercased() {
            style.fillRuleEvenOdd = (rawFillRule == "evenodd")
        }
        if let rawStroke = mergedAttrs["stroke"] {
            style.stroke = parsePaint(rawStroke)
        }
        if let rawStrokeWidth = mergedAttrs["stroke-width"], let v = parseLength(rawStrokeWidth), v.isFinite {
            style.strokeWidth = max(0, min(500, Double(v)))
        }
        if let rawCap = mergedAttrs["stroke-linecap"]?.trimmingCharacters(in: .whitespaces).lowercased() {
            switch rawCap {
            case "round": style.strokeLineCap = .round
            case "square": style.strokeLineCap = .square
            default: style.strokeLineCap = .butt
            }
        }
        if let rawJoin = mergedAttrs["stroke-linejoin"]?.trimmingCharacters(in: .whitespaces).lowercased() {
            switch rawJoin {
            case "round": style.strokeLineJoin = .round
            case "bevel": style.strokeLineJoin = .bevel
            default: style.strokeLineJoin = .miter
            }
        }
        if let rawDash = mergedAttrs["stroke-dasharray"] {
            let trimmed = rawDash.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if trimmed == "none" {
                style.strokeDashArray = []
            } else {
                let nums = Array(parseNumberList(trimmed).filter { $0.isFinite && $0 >= 0 && $0 <= 10_000 }.prefix(maxDashArrayCount))
                if !nums.isEmpty && nums.contains(where: { $0 > 0 }) {
                    style.strokeDashArray = nums
                }
            }
        }
        if let rawStrokeOpacity = mergedAttrs["stroke-opacity"],
           let v = Double(rawStrokeOpacity.trimmingCharacters(in: .whitespaces)),
           v.isFinite {
            style.strokeOpacity = max(0, min(1, v))
        }
        if let rawOpacity = mergedAttrs["opacity"],
           let v = Double(rawOpacity.trimmingCharacters(in: .whitespaces)),
           v.isFinite {
            style.opacity = max(0, min(1, v))
        }
        if let rawFontSize = mergedAttrs["font-size"], let v = parseLength(rawFontSize), v.isFinite, v > 0 {
            style.fontSize = max(1, min(512, v))
        }
        if let rawFontWeight = mergedAttrs["font-weight"]?.trimmingCharacters(in: .whitespaces).lowercased() {
            if rawFontWeight == "bold" || rawFontWeight == "bolder" || (Int(rawFontWeight) ?? 400) >= 600 {
                style.fontWeightBold = true
            } else {
                style.fontWeightBold = false
            }
        }
        if let rawAnchor = mergedAttrs["text-anchor"]?.trimmingCharacters(in: .whitespaces).lowercased() {
            switch rawAnchor {
            case "middle": style.textAnchor = .middle
            case "end": style.textAnchor = .end
            default: style.textAnchor = .start
            }
        }

        return style
    }

    nonisolated static func parsePaint(_ raw: String) -> LCAgentSVGPaint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "none" {
            return LCAgentSVGPaint.none
        }
        if lower == "currentcolor" {
            return .currentColor
        }
        if lower.hasPrefix("url(") {
            return .currentColor
        }
        if let rgba = LCAgentRichColorPalette.parseCSSColor(trimmed) {
            return .color(rgba)
        }
        return nil
    }

    nonisolated static func parseLength(_ raw: String?) -> CGFloat? {
        guard let raw else { return nil }
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }
        for suffix in ["px", "pt", "em", "rem"] {
            if s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count))
                break
            }
        }
        if s.hasSuffix("%") {
            return nil
        }
        guard let val = Double(s), val.isFinite else { return nil }
        return CGFloat(val)
    }

    nonisolated static func parseNumberList(_ raw: String) -> [CGFloat] {
        var numbers: [CGFloat] = []
        var scanner = SVGPathNumberScanner(raw)
        while let num = scanner.nextNumber() {
            numbers.append(num)
        }
        return numbers
    }

    nonisolated static func parsePoints(_ raw: String) -> [CGPoint] {
        guard raw.utf8.count <= maxPathDataUTF8Bytes else { return [] }
        let nums = parseNumberList(raw)
        var points: [CGPoint] = []
        let maxPts = min(nums.count / 2, maxPathCommands)
        points.reserveCapacity(maxPts)
        var i = 0
        while i + 1 < nums.count && points.count < maxPathCommands {
            let pt = CGPoint(x: nums[i], y: nums[i + 1])
            if isValidPoint(pt) {
                points.append(pt)
            }
            i += 2
        }
        return points
    }

    // MARK: Transform Parser

    private nonisolated static func isValidTransform(_ t: CGAffineTransform) -> Bool {
        t.a.isFinite && t.b.isFinite && t.c.isFinite && t.d.isFinite && t.tx.isFinite && t.ty.isFinite
    }

    nonisolated static func parseTransform(_ raw: String?) -> LCAgentSVGTransformMatrix {
        guard let raw, !raw.isEmpty, raw.utf8.count <= 4_096 else { return .identity }
        guard let regex = Self.transformRegex else {
            return .identity
        }
        var combined = CGAffineTransform.identity

        let nsRaw = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: nsRaw.length))

        for match in matches.prefix(32) {
            guard match.numberOfRanges >= 3 else { continue }
            let name = nsRaw.substring(with: match.range(at: 1)).lowercased()
            let argsStr = nsRaw.substring(with: match.range(at: 2))
            let args = parseNumberList(argsStr)
            guard args.allSatisfy({ $0.isFinite }) else { return .identity }

            let step: CGAffineTransform
            switch name {
            case "translate":
                let tx = args.count >= 1 ? args[0] : 0
                let ty = args.count >= 2 ? args[1] : 0
                step = CGAffineTransform(translationX: tx, y: ty)
            case "scale":
                let sx = args.count >= 1 ? args[0] : 1
                let sy = args.count >= 2 ? args[1] : sx
                step = CGAffineTransform(scaleX: sx, y: sy)
            case "rotate":
                let deg = args.count >= 1 ? args[0] : 0
                let rad = deg * .pi / 180.0
                guard rad.isFinite else { return .identity }
                if args.count >= 3 {
                    let cx = args[1]
                    let cy = args[2]
                    step = CGAffineTransform(translationX: -cx, y: -cy)
                        .concatenating(CGAffineTransform(rotationAngle: rad))
                        .concatenating(CGAffineTransform(translationX: cx, y: cy))
                } else {
                    step = CGAffineTransform(rotationAngle: rad)
                }
            case "skewx":
                let deg = args.count >= 1 ? args[0] : 0
                let rad = deg * .pi / 180.0
                let t = tan(rad)
                guard rad.isFinite, t.isFinite, abs(t) <= 1e6 else { return .identity }
                step = CGAffineTransform(a: 1, b: 0, c: t, d: 1, tx: 0, ty: 0)
            case "skewy":
                let deg = args.count >= 1 ? args[0] : 0
                let rad = deg * .pi / 180.0
                let t = tan(rad)
                guard rad.isFinite, t.isFinite, abs(t) <= 1e6 else { return .identity }
                step = CGAffineTransform(a: 1, b: t, c: 0, d: 1, tx: 0, ty: 0)
            case "matrix":
                guard args.count >= 6 else { continue }
                step = CGAffineTransform(a: args[0], b: args[1], c: args[2], d: args[3], tx: args[4], ty: args[5])
            default:
                continue
            }

            guard isValidTransform(step) else { return .identity }
            // SVG applies transforms left-to-right on the coordinate system (right-to-left on points).
            let next = step.concatenating(combined)
            guard isValidTransform(next) else { return .identity }
            combined = next
        }

        return isValidTransform(combined) ? LCAgentSVGTransformMatrix(combined) : .identity
    }

    // MARK: Complete SVG Path Parser (M/L/H/V/C/S/Q/T/A/Z)

    nonisolated static func parsePathData(_ d: String) -> [LCAgentSVGPathCommand] {
        guard d.utf8.count <= maxPathDataUTF8Bytes else { return [] }
        var commands: [LCAgentSVGPathCommand] = []
        var scanner = SVGPathNumberScanner(d)

        var current = CGPoint.zero
        var subpathStart = CGPoint.zero
        var lastCubicControl: CGPoint? = nil
        var lastQuadControl: CGPoint? = nil
        var activeCommand: Character? = nil

        while commands.count < maxPathCommands {
            scanner.skipSeparators()
            guard let peek = scanner.peekChar() else { break }

            if peek.isLetter {
                activeCommand = scanner.consumeChar()
            } else if activeCommand == nil {
                break
            }

            guard let cmd = activeCommand else { break }

            switch cmd {
            case "M", "m":
                guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else {
                    activeCommand = nil
                    break
                }
                let target = (cmd == "m") ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                guard isValidPoint(target) else {
                    activeCommand = nil
                    break
                }
                commands.append(.moveTo(target))
                current = target
                subpathStart = target
                lastCubicControl = nil
                lastQuadControl = nil
                // Subsequent coordinate pairs after M/m are implicit L/l per SVG spec.
                activeCommand = (cmd == "m") ? "l" : "L"

            case "L", "l":
                guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else {
                    activeCommand = nil
                    break
                }
                let target = (cmd == "l") ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                guard isValidPoint(target) else {
                    activeCommand = nil
                    break
                }
                commands.append(.lineTo(target))
                current = target
                lastCubicControl = nil
                lastQuadControl = nil

            case "H", "h":
                guard let x = scanner.nextNumber() else {
                    activeCommand = nil
                    break
                }
                let target = CGPoint(x: cmd == "h" ? current.x + x : x, y: current.y)
                guard isValidPoint(target) else {
                    activeCommand = nil
                    break
                }
                commands.append(.lineTo(target))
                current = target
                lastCubicControl = nil
                lastQuadControl = nil

            case "V", "v":
                guard let y = scanner.nextNumber() else {
                    activeCommand = nil
                    break
                }
                let target = CGPoint(x: current.x, y: cmd == "v" ? current.y + y : y)
                guard isValidPoint(target) else {
                    activeCommand = nil
                    break
                }
                commands.append(.lineTo(target))
                current = target
                lastCubicControl = nil
                lastQuadControl = nil

            case "C", "c":
                guard let x1 = scanner.nextNumber(), let y1 = scanner.nextNumber(),
                      let x2 = scanner.nextNumber(), let y2 = scanner.nextNumber(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else {
                    activeCommand = nil
                    break
                }
                let isRel = (cmd == "c")
                let c1 = isRel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let c2 = isRel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                guard isValidPoint(c1), isValidPoint(c2), isValidPoint(end) else {
                    activeCommand = nil
                    break
                }
                commands.append(.cubicTo(control1: c1, control2: c2, to: end))
                current = end
                lastCubicControl = c2
                lastQuadControl = nil

            case "S", "s":
                guard let x2 = scanner.nextNumber(), let y2 = scanner.nextNumber(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else {
                    activeCommand = nil
                    break
                }
                let isRel = (cmd == "s")
                let c1: CGPoint
                if let prev = lastCubicControl {
                    c1 = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                } else {
                    c1 = current
                }
                let c2 = isRel ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                guard isValidPoint(c1), isValidPoint(c2), isValidPoint(end) else {
                    activeCommand = nil
                    break
                }
                commands.append(.cubicTo(control1: c1, control2: c2, to: end))
                current = end
                lastCubicControl = c2
                lastQuadControl = nil

            case "Q", "q":
                guard let x1 = scanner.nextNumber(), let y1 = scanner.nextNumber(),
                      let x = scanner.nextNumber(), let y = scanner.nextNumber() else {
                    activeCommand = nil
                    break
                }
                let isRel = (cmd == "q")
                let c1 = isRel ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                guard isValidPoint(c1), isValidPoint(end) else {
                    activeCommand = nil
                    break
                }
                commands.append(.quadTo(control: c1, to: end))
                current = end
                lastQuadControl = c1
                lastCubicControl = nil

            case "T", "t":
                guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else {
                    activeCommand = nil
                    break
                }
                let isRel = (cmd == "t")
                let c1: CGPoint
                if let prev = lastQuadControl {
                    c1 = CGPoint(x: 2 * current.x - prev.x, y: 2 * current.y - prev.y)
                } else {
                    c1 = current
                }
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                guard isValidPoint(c1), isValidPoint(end) else {
                    activeCommand = nil
                    break
                }
                commands.append(.quadTo(control: c1, to: end))
                current = end
                lastQuadControl = c1
                lastCubicControl = nil

            case "A", "a":
                guard let rx = scanner.nextNumber(),
                      let ry = scanner.nextNumber(),
                      let xAxisRotation = scanner.nextNumber(),
                      let largeArcFlag = scanner.nextFlag(),
                      let sweepFlag = scanner.nextFlag(),
                      let x = scanner.nextNumber(),
                      let y = scanner.nextNumber() else {
                    activeCommand = nil
                    break
                }
                let isRel = (cmd == "a")
                let end = isRel ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
                guard isValidPoint(end) else {
                    activeCommand = nil
                    break
                }
                let arcCubics = approximateEllipticalArc(
                    from: current,
                    to: end,
                    rx: abs(rx),
                    ry: abs(ry),
                    xAxisRotationDegrees: xAxisRotation,
                    largeArc: largeArcFlag,
                    sweep: sweepFlag
                )
                let remaining = maxPathCommands - commands.count
                if remaining > 0 {
                    commands.append(contentsOf: arcCubics.prefix(remaining))
                }
                current = end
                lastCubicControl = nil
                lastQuadControl = nil

            case "Z", "z":
                commands.append(.close)
                current = subpathStart
                lastCubicControl = nil
                lastQuadControl = nil
                activeCommand = nil

            default:
                activeCommand = nil
            }
        }

        return commands
    }

    /// Converts an SVG elliptical arc segment into accurate cubic Bezier commands
    /// using SVG 1.1 F.6.5 endpoint-to-center parameterization.
    private nonisolated static func approximateEllipticalArc(
        from p1: CGPoint,
        to p2: CGPoint,
        rx rawRx: CGFloat,
        ry rawRy: CGFloat,
        xAxisRotationDegrees: CGFloat,
        largeArc: Bool,
        sweep: Bool
    ) -> [LCAgentSVGPathCommand] {
        guard isValidPoint(p1), isValidPoint(p2) else { return [] }
        guard p1 != p2 else { return [] }
        guard rawRx.isFinite, rawRy.isFinite, xAxisRotationDegrees.isFinite,
              rawRx > 1e-6, rawRy > 1e-6 else {
            return [.lineTo(p2)]
        }

        let phi = Double(xAxisRotationDegrees) * .pi / 180.0
        guard phi.isFinite else { return [.lineTo(p2)] }
        let cosPhi = cos(phi)
        let sinPhi = sin(phi)

        let dx2 = Double(p1.x - p2.x) / 2.0
        let dy2 = Double(p1.y - p2.y) / 2.0
        guard dx2.isFinite, dy2.isFinite else { return [.lineTo(p2)] }

        let x1p = cosPhi * dx2 + sinPhi * dy2
        let y1p = -sinPhi * dx2 + cosPhi * dy2
        guard x1p.isFinite, y1p.isFinite else { return [.lineTo(p2)] }

        var rx = Double(rawRx)
        var ry = Double(rawRy)

        let lambda = (x1p * x1p) / (rx * rx) + (y1p * y1p) / (ry * ry)
        guard lambda.isFinite else { return [.lineTo(p2)] }
        if lambda > 1.0 {
            let scale = sqrt(lambda)
            guard scale.isFinite else { return [.lineTo(p2)] }
            rx *= scale
            ry *= scale
        }
        guard rx.isFinite, ry.isFinite, rx > 1e-9, ry > 1e-9 else { return [.lineTo(p2)] }

        let rxSq = rx * rx
        let rySq = ry * ry
        let x1pSq = x1p * x1p
        let y1pSq = y1p * y1p
        guard rxSq.isFinite, rySq.isFinite, x1pSq.isFinite, y1pSq.isFinite else {
            return [.lineTo(p2)]
        }

        let rxSqRySq = rxSq * rySq
        let rxSqY1pSq = rxSq * y1pSq
        let rySqX1pSq = rySq * x1pSq
        guard rxSqRySq.isFinite, rxSqY1pSq.isFinite, rySqX1pSq.isFinite else {
            return [.lineTo(p2)]
        }

        let numerator = max(0.0, rxSqRySq - rxSqY1pSq - rySqX1pSq)
        let denominator = max(1e-12, rxSqY1pSq + rySqX1pSq)
        let ratio = numerator / denominator
        guard ratio.isFinite, ratio >= 0 else { return [.lineTo(p2)] }
        let coef = (largeArc == sweep ? -1.0 : 1.0) * sqrt(ratio)
        guard coef.isFinite else { return [.lineTo(p2)] }

        let cxp = coef * (rx * y1p / ry)
        let cyp = coef * -(ry * x1p / rx)
        guard cxp.isFinite, cyp.isFinite else { return [.lineTo(p2)] }

        let cx = cosPhi * cxp - sinPhi * cyp + Double(p1.x + p2.x) / 2.0
        let cy = sinPhi * cxp + cosPhi * cyp + Double(p1.y + p2.y) / 2.0
        guard cx.isFinite, cy.isFinite else { return [.lineTo(p2)] }

        func vectorAngle(ux: Double, uy: Double, vx: Double, vy: Double) -> Double? {
            let dot = ux * vx + uy * vy
            let magSq1 = ux * ux + uy * uy
            let magSq2 = vx * vx + vy * vy
            let mag = sqrt(magSq1) * sqrt(magSq2)
            guard dot.isFinite, mag.isFinite, mag > 1e-12 else { return nil }
            let clamped = max(-1.0, min(1.0, dot / mag))
            let angle = acos(clamped)
            guard angle.isFinite else { return nil }
            return (ux * vy - uy * vx) < 0 ? -angle : angle
        }

        let ux = (x1p - cxp) / rx
        let uy = (y1p - cyp) / ry
        let vx = (-x1p - cxp) / rx
        let vy = (-y1p - cyp) / ry
        guard ux.isFinite, uy.isFinite, vx.isFinite, vy.isFinite else {
            return [.lineTo(p2)]
        }

        guard let theta1 = vectorAngle(ux: 1, uy: 0, vx: ux, vy: uy),
              var deltaTheta = vectorAngle(ux: ux, uy: uy, vx: vx, vy: vy) else {
            return [.lineTo(p2)]
        }

        if !sweep && deltaTheta > 0 {
            deltaTheta -= 2.0 * .pi
        } else if sweep && deltaTheta < 0 {
            deltaTheta += 2.0 * .pi
        }
        guard deltaTheta.isFinite else { return [.lineTo(p2)] }

        let rawSegments = ceil(abs(deltaTheta) / (.pi / 2.0))
        guard rawSegments.isFinite else { return [.lineTo(p2)] }
        let segmentCount = Int(max(1.0, min(16.0, rawSegments)))
        let step = deltaTheta / Double(segmentCount)
        let alpha = (4.0 / 3.0) * tan(step / 4.0)
        guard step.isFinite, alpha.isFinite else { return [.lineTo(p2)] }

        func mapPoint(x: Double, y: Double) -> CGPoint? {
            let rxX = rx * x
            let ryY = ry * y
            let px = cosPhi * rxX - sinPhi * ryY + cx
            let py = sinPhi * rxX + cosPhi * ryY + cy
            let pt = CGPoint(x: px, y: py)
            return isValidPoint(pt) ? pt : nil
        }

        var result: [LCAgentSVGPathCommand] = []
        result.reserveCapacity(segmentCount)

        for i in 0..<segmentCount {
            let t1 = theta1 + Double(i) * step
            let t2 = t1 + step

            let cosT1 = cos(t1)
            let sinT1 = sin(t1)
            let cosT2 = cos(t2)
            let sinT2 = sin(t2)

            guard let c1 = mapPoint(x: cosT1 - alpha * sinT1, y: sinT1 + alpha * cosT1),
                  let c2 = mapPoint(x: cosT2 + alpha * sinT2, y: sinT2 - alpha * cosT2),
                  let end = (i == segmentCount - 1) ? Optional(p2) : mapPoint(x: cosT2, y: sinT2) else {
                return [.lineTo(p2)]
            }

            result.append(.cubicTo(control1: c1, control2: c2, to: end))
        }

        return result
    }
}

// MARK: - Compact SVG Number & Flag Scanner

nonisolated private struct SVGPathNumberScanner {
    private let chars: [Character]
    private var index: Int = 0

    nonisolated init(_ text: String) {
        self.chars = Array(text)
    }

    nonisolated mutating func skipSeparators() {
        while index < chars.count {
            let ch = chars[index]
            if ch.isWhitespace || ch == "," {
                index += 1
            } else {
                break
            }
        }
    }

    nonisolated func peekChar() -> Character? {
        guard index < chars.count else { return nil }
        return chars[index]
    }

    nonisolated mutating func consumeChar() -> Character? {
        guard index < chars.count else { return nil }
        let ch = chars[index]
        index += 1
        return ch
    }

    nonisolated mutating func nextFlag() -> Bool? {
        skipSeparators()
        guard index < chars.count else { return nil }
        let ch = chars[index]
        if ch == "0" {
            index += 1
            return false
        }
        if ch == "1" {
            index += 1
            return true
        }
        return nil
    }

    nonisolated mutating func nextNumber() -> CGFloat? {
        skipSeparators()
        guard index < chars.count else { return nil }

        let start = index
        var hasDigits = false
        var hasDecimal = false

        if chars[index] == "+" || chars[index] == "-" {
            index += 1
        }

        while index < chars.count {
            let ch = chars[index]
            if ch.isNumber {
                hasDigits = true
                index += 1
            } else if ch == "." && !hasDecimal {
                hasDecimal = true
                index += 1
            } else {
                break
            }
        }

        if hasDigits && index < chars.count && (chars[index] == "e" || chars[index] == "E") {
            let expStart = index
            index += 1
            if index < chars.count && (chars[index] == "+" || chars[index] == "-") {
                index += 1
            }
            var expDigits = false
            while index < chars.count && chars[index].isNumber {
                expDigits = true
                index += 1
            }
            if !expDigits {
                index = expStart
            }
        }

        guard hasDigits else {
            index = start
            return nil
        }

        let token = String(chars[start..<index])
        guard let value = Double(token), value.isFinite else {
            return nil
        }
        return CGFloat(value)
    }
}

// MARK: - Non-Isolated XMLParserDelegate

nonisolated private final class LCAgentSVGXMLDelegate: NSObject, XMLParserDelegate {
    private struct GroupFrame {
        let style: LCAgentSVGStyle
        let transform: LCAgentSVGTransformMatrix
        var children: [LCAgentSVGNode]
    }

    private struct TextFrame {
        let x: CGFloat
        let y: CGFloat
        let style: LCAgentSVGStyle
        let transform: LCAgentSVGTransformMatrix
        var buffer: String
    }

    var didFindSVG = false
    var documentTitle: String? = nil
    var rootStyle = LCAgentSVGStyle()
    var rootChildren: [LCAgentSVGNode] = []
    var resolvedViewBox = CGRect(x: 0, y: 0, width: 300, height: 150)

    private var groupStack: [GroupFrame] = []
    private var activeText: TextFrame? = nil
    private var capturingTitle = false
    private var titleBuffer = ""
    private var ignoredDepth = 0
    private var totalNodeCount = 0
    private var totalTextChars = 0

    private static let ignoredContainers: Set<String> = [
        "defs", "clippath", "mask", "filter", "lineargradient", "radialgradient",
        "pattern", "metadata", "desc", "style", "script", "marker", "symbol"
    ]

    private func appendNode(_ node: LCAgentSVGNode) {
        guard totalNodeCount < LCAgentSVGParser.maxTotalNodes else { return }
        totalNodeCount += 1
        if groupStack.isEmpty {
            rootChildren.append(node)
        } else {
            groupStack[groupStack.count - 1].children.append(node)
        }
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let tag = elementName.lowercased()

        if ignoredDepth > 0 {
            ignoredDepth += 1
            return
        }

        if Self.ignoredContainers.contains(tag) {
            ignoredDepth = 1
            return
        }

        if tag == "title" {
            capturingTitle = true
            titleBuffer = ""
            return
        }

        if tag == "svg" && !didFindSVG {
            didFindSVG = true
            rootStyle = LCAgentSVGParser.parseStyleAndAttributes(attributeDict)

            var width = LCAgentSVGParser.parseLength(attributeDict["width"])
            var height = LCAgentSVGParser.parseLength(attributeDict["height"])

            if let rawViewBox = attributeDict["viewBox"] ?? attributeDict["viewbox"] {
                let nums = LCAgentSVGParser.parseNumberList(rawViewBox)
                if nums.count >= 4,
                   nums[0].isFinite, nums[1].isFinite,
                   nums[2].isFinite, nums[3].isFinite,
                   nums[2] > 0, nums[3] > 0 {
                    resolvedViewBox = LCAgentSVGParser.sanitizedViewBox(
                        CGRect(x: nums[0], y: nums[1], width: nums[2], height: nums[3])
                    )
                    return
                }
            }
            if width == nil && height != nil { width = height }
            if height == nil && width != nil { height = width }
            resolvedViewBox = LCAgentSVGParser.sanitizedViewBox(
                CGRect(x: 0, y: 0, width: width ?? 300, height: height ?? 150)
            )
            return
        }

        guard didFindSVG else { return }

        if tag == "g" || tag == "svg" {
            guard groupStack.count < LCAgentSVGParser.maxGroupDepth,
                  totalNodeCount < LCAgentSVGParser.maxTotalNodes else {
                ignoredDepth = 1
                return
            }
            let style = LCAgentSVGParser.parseStyleAndAttributes(attributeDict)
            let transform = LCAgentSVGParser.parseTransform(attributeDict["transform"])
            groupStack.append(GroupFrame(style: style, transform: transform, children: []))
            return
        }

        guard totalNodeCount < LCAgentSVGParser.maxTotalNodes else { return }

        let style = LCAgentSVGParser.parseStyleAndAttributes(attributeDict)
        let transform = LCAgentSVGParser.parseTransform(attributeDict["transform"])

        switch tag {
        case "path":
            if let d = attributeDict["d"], !d.isEmpty {
                let cmds = LCAgentSVGParser.parsePathData(d)
                if !cmds.isEmpty {
                    appendNode(.path(commands: cmds, style: style, transform: transform))
                }
            }

        case "rect":
            let x = LCAgentSVGParser.parseLength(attributeDict["x"]) ?? 0
            let y = LCAgentSVGParser.parseLength(attributeDict["y"]) ?? 0
            let w = LCAgentSVGParser.parseLength(attributeDict["width"]) ?? 0
            let h = LCAgentSVGParser.parseLength(attributeDict["height"]) ?? 0
            let rawRx = LCAgentSVGParser.parseLength(attributeDict["rx"])
            let rawRy = LCAgentSVGParser.parseLength(attributeDict["ry"])
            let rx = min(w / 2, max(0, rawRx ?? rawRy ?? 0))
            let ry = min(h / 2, max(0, rawRy ?? rawRx ?? 0))
            if LCAgentSVGParser.isValidPoint(CGPoint(x: x, y: y)),
               LCAgentSVGParser.isValidCoord(w), LCAgentSVGParser.isValidCoord(h),
               w > 0, h > 0, rx.isFinite, ry.isFinite, rx >= 0, ry >= 0 {
                appendNode(.rect(x: x, y: y, width: w, height: h, rx: rx, ry: ry, style: style, transform: transform))
            }

        case "circle":
            let cx = LCAgentSVGParser.parseLength(attributeDict["cx"]) ?? 0
            let cy = LCAgentSVGParser.parseLength(attributeDict["cy"]) ?? 0
            let r = LCAgentSVGParser.parseLength(attributeDict["r"]) ?? 0
            if LCAgentSVGParser.isValidPoint(CGPoint(x: cx, y: cy)),
               LCAgentSVGParser.isValidCoord(r), r > 0 {
                appendNode(.circle(cx: cx, cy: cy, r: r, style: style, transform: transform))
            }

        case "ellipse":
            let cx = LCAgentSVGParser.parseLength(attributeDict["cx"]) ?? 0
            let cy = LCAgentSVGParser.parseLength(attributeDict["cy"]) ?? 0
            let rx = LCAgentSVGParser.parseLength(attributeDict["rx"]) ?? 0
            let ry = LCAgentSVGParser.parseLength(attributeDict["ry"]) ?? 0
            if LCAgentSVGParser.isValidPoint(CGPoint(x: cx, y: cy)),
               LCAgentSVGParser.isValidCoord(rx), LCAgentSVGParser.isValidCoord(ry),
               rx > 0, ry > 0 {
                appendNode(.ellipse(cx: cx, cy: cy, rx: rx, ry: ry, style: style, transform: transform))
            }

        case "line":
            let x1 = LCAgentSVGParser.parseLength(attributeDict["x1"]) ?? 0
            let y1 = LCAgentSVGParser.parseLength(attributeDict["y1"]) ?? 0
            let x2 = LCAgentSVGParser.parseLength(attributeDict["x2"]) ?? 0
            let y2 = LCAgentSVGParser.parseLength(attributeDict["y2"]) ?? 0
            if LCAgentSVGParser.isValidPoint(CGPoint(x: x1, y: y1)),
               LCAgentSVGParser.isValidPoint(CGPoint(x: x2, y: y2)) {
                appendNode(.line(x1: x1, y1: y1, x2: x2, y2: y2, style: style, transform: transform))
            }

        case "polyline", "polygon":
            if let rawPoints = attributeDict["points"] {
                let pts = LCAgentSVGParser.parsePoints(rawPoints)
                if pts.count >= 2 {
                    appendNode(.polyline(points: pts, closed: tag == "polygon", style: style, transform: transform))
                }
            }

        case "text":
            let x = LCAgentSVGParser.parseLength(attributeDict["x"]) ?? 0
            let y = LCAgentSVGParser.parseLength(attributeDict["y"]) ?? 0
            if LCAgentSVGParser.isValidPoint(CGPoint(x: x, y: y)) {
                activeText = TextFrame(x: x, y: y, style: style, transform: transform, buffer: "")
            }

        default:
            break
        }
    }

    nonisolated func parser(_ parser: XMLParser, foundCharacters string: String) {
        if ignoredDepth > 0 { return }
        if capturingTitle {
            let remainingTitle = 512 - titleBuffer.count
            if remainingTitle > 0 {
                titleBuffer += string.count <= remainingTitle ? string : String(string.prefix(remainingTitle))
            }
        } else if activeText != nil {
            let remaining = LCAgentSVGParser.maxTextChars - totalTextChars
            if remaining > 0 {
                let chunk = string.count <= remaining ? string : String(string.prefix(remaining))
                activeText?.buffer += chunk
                totalTextChars += chunk.count
            }
        }
    }

    nonisolated func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let tag = elementName.lowercased()

        if ignoredDepth > 0 {
            ignoredDepth -= 1
            return
        }

        if tag == "title" {
            capturingTitle = false
            let cleaned = titleBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty && documentTitle == nil {
                documentTitle = cleaned
            }
            return
        }

        if tag == "text", let frame = activeText {
            activeText = nil
            let cleaned = frame.buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                appendNode(.text(x: frame.x, y: frame.y, content: cleaned, style: frame.style, transform: frame.transform))
            }
            return
        }

        if (tag == "g" || tag == "svg") && !groupStack.isEmpty {
            let popped = groupStack.removeLast()
            if !popped.children.isEmpty {
                appendNode(.group(children: popped.children, style: popped.style, transform: popped.transform))
            }
        }
    }
}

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
    @State private var showSource = false
    @State private var showFullscreenSheet = false
    @State private var copyTick = 0
    @State private var copiedPNG = false
    @State private var shareItem: LCAgentPNGShareItem? = nil

    var body: some View {
        if svgSource.utf8.count > LCAgentSVGParser.maxSourceUTF8Bytes {
            oversizedFallbackCard
        } else {
            let document = LCAgentSVGParser.parse(svgSource)

            if let document {
                if showSource {
                    VStack(alignment: .leading, spacing: 6) {
                        svgHeaderBar(document: document)
                            .padding(.horizontal, 12)
                            .padding(.top, 10)
                        LCAgentCodeBlockView(language: "svg", code: svgSource, isClosed: isClosed)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)
                    }
                    .background {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color(.tertiarySystemGroupedBackground))
                    }
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
                    }
                } else {
                    svgCard(document: document)
                }
            } else if !isClosed {
                LCAgentRichStreamingCard(
                    badge: "SVG",
                    systemImage: "scribble.variable",
                    statusText: "Drawing vector graphic…"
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
                LCAgentBadgePill("SVG", systemImage: "scribble.variable", tint: .purple)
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
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.tertiarySystemGroupedBackground))
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        }
    }

    private func svgCard(document: LCAgentSVGDocument) -> some View {
        let aspect = max(0.35, min(3.2, document.intrinsicSize.width / max(1, document.intrinsicSize.height)))
        let currentColor: Color = backdrop == .dark ? .white : (backdrop == .light ? .black : .primary)

        return VStack(alignment: .leading, spacing: 10) {
            svgHeaderBar(document: document)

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
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.tertiarySystemGroupedBackground))
        }
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
        }
        .sheet(isPresented: $showFullscreenSheet) {
            LCAgentSVGFullscreenSheet(
                document: document,
                initialBackdrop: backdrop
            )
        }
        .sheet(item: $shareItem) { item in
            ActivityViewController(activityItems: [item.url])
                .presentationDetents([.medium, .large])
        }
        .task(id: copyTick) {
            guard copyTick > 0 else { return }
            try? await Task.sleep(for: .seconds(1.8))
            copiedPNG = false
        }
    }

    private func svgHeaderBar(document: LCAgentSVGDocument) -> some View {
        HStack(alignment: .center, spacing: 6) {
            LCAgentBadgePill("SVG", systemImage: "scribble.variable", tint: .purple)

            if let title = document.title {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            } else {
                Text("\(Int(document.intrinsicSize.width.rounded()))×\(Int(document.intrinsicSize.height.rounded()))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            HStack(spacing: 2) {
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

                LCAgentRichIconButton(
                    systemImage: copiedPNG ? "checkmark" : "photo.on.rectangle",
                    accessibilityLabel: copiedPNG ? "SVG PNG copied" : "Copy SVG as 3x PNG",
                    tint: copiedPNG ? .green : .secondary
                ) {
                    let snapshot = makeExportSnapshot(document: document)
                    if LCAgentPNGExportHelper.copyPNG(snapshot, width: 390, colorScheme: colorScheme) {
                        copiedPNG = true
                        copyTick += 1
                    }
                }
                .sensoryFeedback(.success, trigger: copyTick)

                LCAgentRichIconButton(
                    systemImage: "square.and.arrow.up",
                    accessibilityLabel: "Share SVG as 3x PNG"
                ) {
                    let snapshot = makeExportSnapshot(document: document)
                    let name = document.title ?? "vector-graphic"
                    if let url = LCAgentPNGExportHelper.writeTempPNG(snapshot, filename: name, width: 390, colorScheme: colorScheme) {
                        shareItem = LCAgentPNGShareItem(url: url)
                    }
                }

                LCAgentRichIconButton(
                    systemImage: "chevron.left.forwardslash.chevron.right",
                    accessibilityLabel: showSource ? "Show rendered SVG" : "View SVG source",
                    isActive: showSource
                ) {
                    withAnimation(.snappy(duration: 0.2)) {
                        showSource.toggle()
                    }
                }
            }
        }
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

                ScrollView([.horizontal, .vertical], showsIndicators: false) {
                    LCAgentSVGCanvasView(document: document, currentColor: currentColor)
                        .aspectRatio(document.intrinsicSize, contentMode: .fit)
                        .frame(width: 340 * effectiveScale, height: 340 * effectiveScale)
                        .padding(32)
                }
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
                        Image(systemName: copiedPNG ? "checkmark" : "photo.on.rectangle")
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
                            shareItem = LCAgentPNGShareItem(url: url)
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Share as 3x PNG")
                }
            }
        }
        .sheet(item: $shareItem) { item in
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
