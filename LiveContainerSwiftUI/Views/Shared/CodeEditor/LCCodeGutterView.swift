//
//  LCCodeGutterView.swift
//  LiveContainerSwiftUI
//
//  Synchronized line-number and inline diagnostic gutter view for LCCodeTextView.
//

import UIKit

// MARK: - Line-Number & Diagnostic Gutter

@MainActor
final class LCCodeGutterView: UIView {
    weak var textView: LCCodeTextView?
    private var renderedLineFrames: [(line: Int, minY: CGFloat, maxY: CGFloat)] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = true
        contentMode = .redraw
        isUserInteractionEnabled = true

        let tapGesture = UITapGestureRecognizer(target: self, action: #selector(handleGutterTap(_:)))
        addGestureRecognizer(tapGesture)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleGutterTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, let textView else { return }
        let point = gesture.location(in: self)
        let tolerance: CGFloat = 4.0

        let tappedLine: Int? = renderedLineFrames.first { frame in
            point.y >= (frame.minY - tolerance) && point.y <= (frame.maxY + tolerance)
        }?.line

        guard let tappedLine else { return }
        let lineDiags = textView.diagnostics(forLine: tappedLine)
        guard !lineDiags.isEmpty else { return }
        textView.onInspectLineDiagnostics?(tappedLine, lineDiags)
    }

    override func draw(_ rect: CGRect) {
        renderedLineFrames.removeAll(keepingCapacity: true)
        guard let textView else { return }
        let palette = LCCodeSyntaxPalette.adaptive
        let traits = traitCollection

        palette.gutterBackground.resolvedColor(with: traits).setFill()
        UIRectFill(rect)

        // Trailing hairline separator
        let separatorWidth: CGFloat = 1.0 / max(traitCollection.displayScale, 1.0)
        palette.gutterSeparator.resolvedColor(with: traits).setFill()
        UIRectFill(CGRect(x: bounds.width - separatorWidth, y: rect.minY, width: separatorWidth, height: rect.height))

        let layoutManager = textView.layoutManager
        let textContainer = textView.textContainer
        let textInsetTop = textView.textContainerInset.top
        let contentOffsetY = textView.contentOffset.y
        let lineStarts = textView.lineStartOffsets
        let diagnosticMap = textView.highestSeverityByLine
        let activeLine = textView.currentCursorLine

        let baseFont = textView.codeFont
        let gutterFont = UIFont.monospacedDigitSystemFont(
            ofSize: max(10, baseFont.pointSize - 2),
            weight: .regular
        )
        let activeGutterFont = UIFont.monospacedDigitSystemFont(
            ofSize: max(10, baseFont.pointSize - 2),
            weight: .semibold
        )
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .right

        let normalAttrs: [NSAttributedString.Key: Any] = [
            .font: gutterFont,
            .foregroundColor: palette.gutterLineNumber.resolvedColor(with: traits),
            .paragraphStyle: paragraphStyle
        ]
        let activeAttrs: [NSAttributedString.Key: Any] = [
            .font: activeGutterFont,
            .foregroundColor: palette.gutterActiveLineNumber.resolvedColor(with: traits),
            .paragraphStyle: paragraphStyle
        ]

        let visibleTextRect = CGRect(
            x: 0,
            y: max(0, contentOffsetY - textInsetTop),
            width: textContainer.size.width,
            height: bounds.height + textInsetTop + 40
        )
        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: visibleTextRect, in: textContainer)
        guard visibleGlyphRange.length > 0 else {
            // Draw line 1 for empty document
            let firstLineY = textInsetTop - contentOffsetY
            renderedLineFrames.append((line: 1, minY: firstLineY, maxY: firstLineY + baseFont.lineHeight))
            drawGutterRow(
                lineNumber: 1,
                y: firstLineY,
                height: baseFont.lineHeight,
                severity: diagnosticMap[1],
                isStale: textView.isLineStale(1),
                isActive: activeLine == 1,
                normalAttrs: normalAttrs,
                activeAttrs: activeAttrs,
                palette: palette,
                traits: traits
            )
            return
        }

        var drawnLines = Set<Int>()
        var lastLineRectMaxY: CGFloat = textInsetTop - contentOffsetY
        var lastLineHeight: CGFloat = baseFont.lineHeight

        layoutManager.enumerateLineFragments(forGlyphRange: visibleGlyphRange) { lineRect, _, _, glyphRange, _ in
            let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
            let lineNumber = Self.lineNumber(forUTF16Offset: charRange.location, lineStarts: lineStarts)
            let y = lineRect.minY + textInsetTop - contentOffsetY
            lastLineRectMaxY = y + lineRect.height
            lastLineHeight = lineRect.height

            if !drawnLines.contains(lineNumber) {
                drawnLines.insert(lineNumber)
                self.renderedLineFrames.append((line: lineNumber, minY: y, maxY: y + lineRect.height))
                self.drawGutterRow(
                    lineNumber: lineNumber,
                    y: y,
                    height: lineRect.height,
                    severity: diagnosticMap[lineNumber],
                    isStale: textView.isLineStale(lineNumber),
                    isActive: lineNumber == activeLine,
                    normalAttrs: normalAttrs,
                    activeAttrs: activeAttrs,
                    palette: palette,
                    traits: traits
                )
            } else if let idx = self.renderedLineFrames.lastIndex(where: { $0.line == lineNumber }) {
                self.renderedLineFrames[idx].maxY = max(self.renderedLineFrames[idx].maxY, y + lineRect.height)
            }
        }

        // Extra trailing empty line (e.g., text ends with "\n")
        if textView.text.hasSuffix("\n") {
            let trailingLine = lineStarts.count
            if !drawnLines.contains(trailingLine) && lastLineRectMaxY < bounds.height {
                renderedLineFrames.append((line: trailingLine, minY: lastLineRectMaxY, maxY: lastLineRectMaxY + lastLineHeight))
                drawGutterRow(
                    lineNumber: trailingLine,
                    y: lastLineRectMaxY,
                    height: lastLineHeight,
                    severity: diagnosticMap[trailingLine],
                    isStale: textView.isLineStale(trailingLine),
                    isActive: trailingLine == activeLine,
                    normalAttrs: normalAttrs,
                    activeAttrs: activeAttrs,
                    palette: palette,
                    traits: traits
                )
            }
        }
    }

    private func drawGutterRow(
        lineNumber: Int,
        y: CGFloat,
        height: CGFloat,
        severity: LCStudioDiagnosticSeverity?,
        isStale: Bool,
        isActive: Bool,
        normalAttrs: [NSAttributedString.Key: Any],
        activeAttrs: [NSAttributedString.Key: Any],
        palette: LCCodeSyntaxPalette,
        traits: UITraitCollection
    ) {
        if let severity {
            let staleAlpha: CGFloat = isStale ? 0.45 : 1.0
            let bgColor: UIColor
            switch severity {
            case .error: bgColor = palette.errorLineTint
            case .warning: bgColor = palette.warningLineTint
            case .note: bgColor = palette.noteLineTint
            }
            bgColor.resolvedColor(with: traits).withAlphaComponent(bgColor.resolvedColor(with: traits).cgColor.alpha * staleAlpha).setFill()
            UIRectFill(CGRect(x: 0, y: y, width: bounds.width - 1, height: height))

            let dotColor: UIColor
            switch severity {
            case .error: dotColor = .systemRed
            case .warning: dotColor = .systemOrange
            case .note: dotColor = .systemBlue
            }
            let dotSize: CGFloat = 7
            let dotRect = CGRect(
                x: 5,
                y: y + (height - dotSize) * 0.5,
                width: dotSize,
                height: dotSize
            )
            dotColor.resolvedColor(with: traits).withAlphaComponent(staleAlpha).setFill()
            UIBezierPath(ovalIn: dotRect).fill()
        }

        let label = "\(lineNumber)" as NSString
        let attrs = isActive ? activeAttrs : normalAttrs
        let font = (attrs[.font] as? UIFont) ?? UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let textY = y + max(0, (height - font.lineHeight) * 0.5)
        let textRect = CGRect(x: 13, y: textY, width: max(8, bounds.width - 20), height: font.lineHeight + 2)
        label.draw(in: textRect, withAttributes: attrs)
    }

    private static func lineNumber(forUTF16Offset offset: Int, lineStarts: [Int]) -> Int {
        guard !lineStarts.isEmpty else { return 1 }
        var low = 0
        var high = lineStarts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if lineStarts[mid] <= offset {
                low = mid
            } else {
                high = mid - 1
            }
        }
        return low + 1
    }
}
