//
//  LCSvgPathParser.swift
//  LiveContainerSwiftUI
//
//  Complete SVG path data (`d`) parser (M/L/H/V/C/S/Q/T/A/Z), elliptical arc
//  to cubic Bezier approximation, and compact SVG number/flag scanner.
//

import CoreGraphics
import Foundation

extension LCAgentSVGParser {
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

nonisolated struct SVGPathNumberScanner {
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
