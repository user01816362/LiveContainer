//
//  LCSvgParserAndAST.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift non-UI SVG AST models, style/paint/transform parsers, and
//  non-isolated XMLParserDelegate for AI ```svg rich blocks.
//

import CoreGraphics
import Foundation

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
