//
//  LCCodeTextView.swift
//  LiveContainerSwiftUI
//
//  Custom TextKit 1 UITextView backing the Studio code editor with adaptive
//  syntax highlighting, diagnostic line tinting & squiggles, gutter sync,
//  jump-to-line flash, and hardware-keyboard-aware input accessory visibility.
//

import UIKit

#if canImport(GameController)
import GameController
#endif

// MARK: - Custom UITextView (`LCCodeTextView`)

@MainActor
final class LCCodeTextView: UITextView {
    private let gutterView = LCCodeGutterView()
    private var codingAccessoryView: LCCodeKeyboardAccessoryView?
    private var highlightDebounceTask: Task<Void, Never>?
    private var jumpFlashClearTask: Task<Void, Never>?
    private var flashedLine: Int?
    private var pendingJumpLine: Int?
    private var isApplyingSyntaxHighlight = false
    private var lastAppliedFont: UIFont?
    private var needsFullFontPass = true
    private var cachedGutterWidth: CGFloat = 46

    var language: LCCodeSyntaxLanguage = .swift
    private(set) var diagnostics: [LCStudioDiagnostic] = []
    private(set) var isDiagnosticsStale: Bool = false
    var onSaveShortcut: (() -> Void)?
    var onInspectLineDiagnostics: ((Int, [LCStudioDiagnostic]) -> Void)?

    private(set) var lineStartOffsets: [Int] = [0]
    private(set) var highestSeverityByLine: [Int: LCStudioDiagnosticSeverity] = [:]
    private(set) var diagnosticsByLine: [Int: [LCStudioDiagnostic]] = [:]
    private(set) var currentCursorLine: Int = 1

    var codeFont: UIFont {
        let base = UIFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
        return UIFontMetrics(forTextStyle: .footnote).scaledFont(for: base)
    }

    init() {
        // Explicit TextKit 1 stack guarantees deterministic, O(visible lines) line-fragment geometry
        // for synchronized line-number gutters and instant jump-to-line across large source files.
        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let textContainer = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        super.init(frame: .zero, textContainer: textContainer)
        configureView()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            highlightDebounceTask?.cancel()
            highlightDebounceTask = nil
            jumpFlashClearTask?.cancel()
            jumpFlashClearTask = nil
        }
    }

    private func configureView() {
        backgroundColor = .systemBackground
        font = codeFont
        textColor = .label
        autocorrectionType = .no
        autocapitalizationType = .none
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        spellCheckingType = .no
        keyboardDismissMode = .interactive
        alwaysBounceVertical = true
        isFindInteractionEnabled = true
        allowsEditingTextAttributes = false
        adjustsFontForContentSizeCategory = true
        textContainer.lineFragmentPadding = 6

        gutterView.textView = self
        addSubview(gutterView)

        let accessory = LCCodeKeyboardAccessoryView(textView: self)
        self.codingAccessoryView = accessory
        updateInputAccessoryVisibility()

        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitPreferredContentSizeCategory.self]) { (self: LCCodeTextView, _) in
            self.font = self.codeFont
            self.needsFullFontPass = true
            self.updateGutterMetrics()
            self.applySyntaxHighlightingNow()
            self.gutterView.setNeedsDisplay()
        }

        #if canImport(GameController)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHardwareKeyboardChanged),
            name: .GCKeyboardDidConnect,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleHardwareKeyboardChanged),
            name: .GCKeyboardDidDisconnect,
            object: nil
        )
        #endif

        updateGutterMetrics()
    }

    override var keyCommands: [UIKeyCommand]? {
        var commands = super.keyCommands ?? []
        let saveCmd = UIKeyCommand(
            title: "Save File",
            action: #selector(handleSaveKeyCommand),
            input: "s",
            modifierFlags: .command
        )
        commands.append(saveCmd)
        return commands
    }

    @objc private func handleSaveKeyCommand() {
        onSaveShortcut?()
    }

    @objc private func handleHardwareKeyboardChanged() {
        updateInputAccessoryVisibility()
    }

    func updateInputAccessoryVisibility() {
        let hasHardwareKeyboard: Bool
        #if canImport(GameController)
        hasHardwareKeyboard = GCKeyboard.coalesced != nil
        #else
        hasHardwareKeyboard = false
        #endif

        let desiredAccessory: UIView? = (isEditable && !hasHardwareKeyboard) ? codingAccessoryView : nil
        if inputAccessoryView !== desiredAccessory {
            inputAccessoryView = desiredAccessory
            if isFirstResponder {
                reloadInputViews()
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let pending = pendingJumpLine, bounds.width > 0, bounds.height > 0 {
            pendingJumpLine = nil
            scrollToLine(pending, animated: false)
        }
        syncGutterFrame()
    }

    func markNeedsFullFontPass() {
        needsFullFontPass = true
    }

    func updateDiagnostics(
        _ newDiagnostics: [LCStudioDiagnostic],
        isStale: Bool = false,
        applyHighlight: Bool = true
    ) {
        guard diagnostics != newDiagnostics || isDiagnosticsStale != isStale else { return }
        diagnostics = newDiagnostics
        isDiagnosticsStale = isStale
        rebuildDiagnosticIndex()
        if applyHighlight {
            applySyntaxHighlightingNow()
        }
        gutterView.setNeedsDisplay()
    }

    func diagnostics(forLine line: Int) -> [LCStudioDiagnostic] {
        diagnosticsByLine[line] ?? []
    }

    func isLineStale(_ line: Int) -> Bool {
        guard isDiagnosticsStale else { return false }
        let lineDiags = diagnosticsByLine[line] ?? []
        guard !lineDiags.isEmpty else { return false }
        return lineDiags.allSatisfy { $0.source == nil || $0.source == .build }
    }

    func syncGutterFrame() {
        let width = cachedGutterWidth
        let frame = CGRect(
            x: 0,
            y: contentOffset.y,
            width: width,
            height: bounds.height
        )
        if gutterView.frame != frame {
            gutterView.frame = frame
        }
        bringSubviewToFront(gutterView)
        gutterView.setNeedsDisplay()
    }

    func insertCodeSnippet(_ snippet: String, cursorBackOffset: Int) {
        guard isEditable else { return }
        let selected = selectedRange
        if cursorBackOffset > 0 && selected.length > 0 && snippet.count == 2 {
            // Wrap current selection with paired delimiter (e.g., (), {}, [], "")
            let open = String(snippet.prefix(1))
            let close = String(snippet.suffix(1))
            let nsText = (text ?? "") as NSString
            if NSMaxRange(selected) <= nsText.length,
               let targetRange = selectedTextRange ?? textRange(from: beginningOfDocument, to: beginningOfDocument) {
                let inner = nsText.substring(with: selected)
                replace(targetRange, withText: open + inner + close)
                selectedRange = NSRange(location: selected.location + 1, length: selected.length)
                codingAccessoryView?.refreshUndoRedoState()
                return
            }
        }

        insertText(snippet)
        if cursorBackOffset > 0 {
            let current = selectedRange
            let target = max(0, current.location - cursorBackOffset)
            selectedRange = NSRange(location: target, length: 0)
        }
        codingAccessoryView?.refreshUndoRedoState()
    }

    func presentFindNavigator() {
        if let findInteraction {
            findInteraction.presentFindNavigator(showingReplace: isEditable)
        }
    }

    func prepareLineMetricsWithoutHighlighting() {
        rebuildLineStartIndex()
        updateGutterMetrics()
        updateCursorLine()
        codingAccessoryView?.refreshUndoRedoState()
        gutterView.setNeedsDisplay()
    }

    func refreshAfterTextMutation(immediate: Bool) {
        rebuildLineStartIndex()
        updateGutterMetrics()
        updateCursorLine()
        codingAccessoryView?.refreshUndoRedoState()

        if immediate || (text?.utf16.count ?? 0) <= 4_096 {
            highlightDebounceTask?.cancel()
            highlightDebounceTask = nil
            applySyntaxHighlightingNow()
        } else {
            highlightDebounceTask?.cancel()
            highlightDebounceTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
                self?.applySyntaxHighlightingNow()
            }
        }
        gutterView.setNeedsDisplay()
    }

    func updateCursorLine() {
        let offset = selectedRange.location
        let line = Self.lineNumber(forUTF16Offset: offset, lineStarts: lineStartOffsets)
        if line != currentCursorLine {
            currentCursorLine = line
            gutterView.setNeedsDisplay()
        }
    }

    func jumpTo(line targetLine: Int, applyHighlight: Bool = true) {
        rebuildLineStartIndex()
        guard !lineStartOffsets.isEmpty else { return }
        let clampedIndex = max(0, min(targetLine - 1, lineStartOffsets.count - 1))
        let startOffset = lineStartOffsets[clampedIndex]
        let totalLength = (text as NSString?)?.length ?? 0
        let safeLocation = min(startOffset, totalLength)

        selectedRange = NSRange(location: safeLocation, length: 0)
        updateCursorLine()

        if bounds.width > 0 && bounds.height > 0 {
            pendingJumpLine = nil
            scrollToLine(clampedIndex + 1, animated: true)
        } else {
            pendingJumpLine = clampedIndex + 1
        }

        flashedLine = clampedIndex + 1
        if applyHighlight {
            applySyntaxHighlightingNow()
        }
        jumpFlashClearTask?.cancel()
        jumpFlashClearTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled, let self else { return }
            self.flashedLine = nil
            self.applySyntaxHighlightingNow()
        }
    }

    private func scrollToLine(_ oneBasedLine: Int, animated: Bool) {
        guard !lineStartOffsets.isEmpty else { return }
        let clampedIndex = max(0, min(oneBasedLine - 1, lineStartOffsets.count - 1))
        let startOffset = lineStartOffsets[clampedIndex]
        let totalLength = (text as NSString?)?.length ?? 0
        let safeLocation = min(startOffset, totalLength)

        layoutManager.ensureLayout(for: textContainer)
        guard layoutManager.numberOfGlyphs > 0 || !layoutManager.extraLineFragmentRect.isEmpty else { return }

        let lineRect: CGRect
        if safeLocation >= totalLength && !layoutManager.extraLineFragmentRect.isEmpty {
            lineRect = layoutManager.extraLineFragmentRect
        } else if totalLength > 0 {
            let glyphIndex = layoutManager.glyphIndexForCharacter(at: max(0, min(safeLocation, totalLength - 1)))
            lineRect = layoutManager.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        } else {
            return
        }

        let targetY = lineRect.minY + textContainerInset.top - bounds.height * 0.32
        let maxOffsetY = max(-adjustedContentInset.top, contentSize.height - bounds.height + adjustedContentInset.bottom)
        let clampedY = max(-adjustedContentInset.top, min(targetY, maxOffsetY))
        setContentOffset(CGPoint(x: contentOffset.x, y: clampedY), animated: animated)
    }

    // MARK: - Indexing & Highlighting

    private func rebuildLineStartIndex() {
        let nsString = (text ?? "") as NSString
        let length = nsString.length
        var starts: [Int] = [0]
        starts.reserveCapacity(max(16, length / 32))

        var index = 0
        while index < length {
            let lineRange = nsString.lineRange(for: NSRange(location: index, length: 0))
            let nextStart = NSMaxRange(lineRange)
            if nextStart < length {
                starts.append(nextStart)
            } else if nextStart == length && length > 0 && nsString.character(at: length - 1) == 0x0A {
                starts.append(length)
            }
            if nextStart <= index { break }
            index = nextStart
        }
        lineStartOffsets = starts
    }

    private func rebuildDiagnosticIndex() {
        var map: [Int: LCStudioDiagnosticSeverity] = [:]
        var byLine: [Int: [LCStudioDiagnostic]] = [:]
        for diag in diagnostics {
            guard let line = diag.line, line > 0 else { continue }
            byLine[line, default: []].append(diag)
            if let existing = map[line] {
                if severityRank(diag.severity) > severityRank(existing) {
                    map[line] = diag.severity
                }
            } else {
                map[line] = diag.severity
            }
        }
        highestSeverityByLine = map
        diagnosticsByLine = byLine
    }

    private func severityRank(_ severity: LCStudioDiagnosticSeverity) -> Int {
        switch severity {
        case .error: return 3
        case .warning: return 2
        case .note: return 1
        }
    }

    private func updateGutterMetrics() {
        let digits = max(3, String(max(1, lineStartOffsets.count)).count)
        let sampleFont = UIFont.monospacedDigitSystemFont(ofSize: max(10, codeFont.pointSize - 2), weight: .semibold)
        let sample = String(repeating: "8", count: digits) as NSString
        let textWidth = ceil(sample.size(withAttributes: [.font: sampleFont]).width)
        let computed = max(44, textWidth + 24)
        if abs(computed - cachedGutterWidth) > 0.5 || abs(textContainerInset.left - (computed + 6)) > 0.5 {
            cachedGutterWidth = computed
            textContainerInset = UIEdgeInsets(top: 10, left: computed + 6, bottom: 28, right: 10)
            syncGutterFrame()
        }
    }

    func applySyntaxHighlightingNow() {
        // Never mutate attributed text during active IME composition.
        guard markedTextRange == nil, !isApplyingSyntaxHighlight else { return }

        let rawString = textStorage.string
        let totalLength = (rawString as NSString).length
        let fullRange = NSRange(location: 0, length: totalLength)
        let palette = LCCodeSyntaxPalette.adaptive
        let traits = traitCollection
        let activeFont = codeFont

        isApplyingSyntaxHighlight = true
        defer { isApplyingSyntaxHighlight = false }

        let savedSelection = selectedRange
        textStorage.beginEditing()

        if totalLength > 0 {
            let plainColor = palette.plain.resolvedColor(with: traits)
            if needsFullFontPass || lastAppliedFont != activeFont {
                textStorage.addAttributes([
                    .font: activeFont,
                    .foregroundColor: plainColor
                ], range: fullRange)
                lastAppliedFont = activeFont
                needsFullFontPass = false
            } else {
                textStorage.addAttribute(.foregroundColor, value: plainColor, range: fullRange)
            }
            textStorage.removeAttribute(.backgroundColor, range: fullRange)
            textStorage.removeAttribute(.underlineStyle, range: fullRange)
            textStorage.removeAttribute(.underlineColor, range: fullRange)

            // Guard extremely huge files from blocking the main thread while still coloring full code files.
            let highlightLimit = min(totalLength, 200_000)
            let highlightRange = NSRange(location: 0, length: highlightLimit)
            let rules = LCCodeSyntaxRules.rules(for: language)

            for rule in rules {
                let color = palette[keyPath: rule.colorKeyPath].resolvedColor(with: traits)
                rule.regex.enumerateMatches(in: rawString, options: [], range: highlightRange) { match, _, _ in
                    guard let match else { return }
                    let range = rule.captureGroup < match.numberOfRanges
                        ? match.range(at: rule.captureGroup)
                        : match.range
                    if range.location != NSNotFound && range.length > 0 && NSMaxRange(range) <= totalLength {
                        textStorage.addAttribute(.foregroundColor, value: color, range: range)
                    }
                }
            }

            // Combined left-to-right pass for strings & comments so comment markers inside
            // strings never turn into comments and quotes inside comments don't leak.
            let combinedStringCommentRegex: NSRegularExpression?
            switch language {
            case .swift: combinedStringCommentRegex = LCCodeSyntaxRules.swiftStringOrCommentRegex
            case .cFamily: combinedStringCommentRegex = LCCodeSyntaxRules.cFamilyStringOrCommentRegex
            case .javascript: combinedStringCommentRegex = LCCodeSyntaxRules.javascriptStringOrCommentRegex
            case .css: combinedStringCommentRegex = LCCodeSyntaxRules.cssStringOrCommentRegex
            case .shell: combinedStringCommentRegex = LCCodeSyntaxRules.shellStringOrCommentRegex
            case .python: combinedStringCommentRegex = LCCodeSyntaxRules.pythonStringOrCommentRegex
            case .yaml: combinedStringCommentRegex = LCCodeSyntaxRules.yamlStringOrCommentRegex
            case .dockerfile: combinedStringCommentRegex = LCCodeSyntaxRules.dockerfileStringOrCommentRegex
            default: combinedStringCommentRegex = nil
            }
            if let combinedStringCommentRegex {
                let stringColor = palette.string.resolvedColor(with: traits)
                let commentColor = palette.comment.resolvedColor(with: traits)
                combinedStringCommentRegex.enumerateMatches(in: rawString, options: [], range: highlightRange) { match, _, _ in
                    guard let match else { return }
                    if match.numberOfRanges > 1 {
                        let stringRange = match.range(at: 1)
                        if stringRange.location != NSNotFound && stringRange.length > 0 && NSMaxRange(stringRange) <= totalLength {
                            textStorage.addAttribute(.foregroundColor, value: stringColor, range: stringRange)
                            return
                        }
                    }
                    if match.numberOfRanges > 2 {
                        let commentRange = match.range(at: 2)
                        if commentRange.location != NSNotFound && commentRange.length > 0 && NSMaxRange(commentRange) <= totalLength {
                            textStorage.addAttribute(.foregroundColor, value: commentColor, range: commentRange)
                        }
                    }
                }
            }

            // Apply line-level diagnostic tints (dimmed when build diagnostics are stale)
            for (line, severity) in highestSeverityByLine {
                guard let lineRange = utf16Range(forLine: line, totalLength: totalLength) else { continue }
                let bgColor: UIColor
                switch severity {
                case .error: bgColor = palette.errorLineTint
                case .warning: bgColor = palette.warningLineTint
                case .note: bgColor = palette.noteLineTint
                }
                let resolved = bgColor.resolvedColor(with: traits)
                let finalColor = isLineStale(line)
                    ? resolved.withAlphaComponent(resolved.cgColor.alpha * 0.45)
                    : resolved
                textStorage.addAttribute(
                    .backgroundColor,
                    value: finalColor,
                    range: lineRange
                )
            }

            // Apply column-accurate inline dotted underlines (squiggles), lowest severity first so errors win.
            let nsString = rawString as NSString
            let underlineStyleValue = NSUnderlineStyle.patternDot.rawValue | NSUnderlineStyle.single.rawValue
            let sortedForSquiggles = diagnostics.sorted { severityRank($0.severity) < severityRank($1.severity) }
            for diag in sortedForSquiggles {
                guard let spanRange = diagnosticTokenRange(for: diag, in: nsString, totalLength: totalLength) else { continue }
                let baseColor: UIColor
                switch diag.severity {
                case .error: baseColor = .systemRed
                case .warning: baseColor = .systemOrange
                case .note: baseColor = .systemBlue
                }
                let isStaleDiag = isDiagnosticsStale && (diag.source == nil || diag.source == .build)
                let underlineColor = baseColor.resolvedColor(with: traits).withAlphaComponent(isStaleDiag ? 0.45 : 1.0)
                textStorage.addAttributes([
                    .underlineStyle: underlineStyleValue,
                    .underlineColor: underlineColor
                ], range: spanRange)
            }

            // Temporary jump-to-line flash tint
            if let flashedLine, let lineRange = utf16Range(forLine: flashedLine, totalLength: totalLength) {
                textStorage.addAttribute(
                    .backgroundColor,
                    value: palette.jumpFlashTint.resolvedColor(with: traits),
                    range: lineRange
                )
            }
        }

        textStorage.endEditing()

        // Ensure typing attributes stay consistent for freshly entered characters
        typingAttributes = [
            .font: activeFont,
            .foregroundColor: palette.plain.resolvedColor(with: traits)
        ]

        if savedSelection.location <= totalLength && NSMaxRange(savedSelection) <= totalLength {
            if selectedRange != savedSelection {
                selectedRange = savedSelection
            }
        }
    }

    private func diagnosticTokenRange(
        for diag: LCStudioDiagnostic,
        in nsString: NSString,
        totalLength: Int
    ) -> NSRange? {
        guard let line = diag.line, line > 0,
              let rawLineRange = utf16Range(forLine: line, totalLength: totalLength) else {
            return nil
        }

        // Strip trailing line break characters so underlines never extend onto empty newline space.
        var lineEnd = NSMaxRange(rawLineRange)
        while lineEnd > rawLineRange.location {
            let ch = nsString.character(at: lineEnd - 1)
            if ch == 0x0A || ch == 0x0D {
                lineEnd -= 1
            } else {
                break
            }
        }
        guard lineEnd > rawLineRange.location else { return nil }

        if let col = diag.column, col > 0 {
            let startOffset = min(rawLineRange.location + (col - 1), lineEnd - 1)
            if let endCol = diag.endColumn, endCol > col, (diag.endLine == nil || diag.endLine == line) {
                let endOffset = min(rawLineRange.location + (endCol - 1), lineEnd)
                let len = max(1, endOffset - startOffset)
                return NSRange(location: startOffset, length: min(len, totalLength - startOffset))
            }
            if let endLine = diag.endLine, endLine > line,
               let endLineRange = utf16Range(forLine: endLine, totalLength: totalLength) {
                let endCol = max(1, diag.endColumn ?? 1)
                let endOffset = min(endLineRange.location + (endCol - 1), totalLength)
                if endOffset > startOffset {
                    return NSRange(location: startOffset, length: endOffset - startOffset)
                }
            }

            // Expand from column across the identifier token so single-column compiler diagnostics underline the full word.
            var endOffset = startOffset
            while endOffset < lineEnd {
                let ch = nsString.character(at: endOffset)
                let isIdent = (ch >= 0x30 && ch <= 0x39)
                    || (ch >= 0x41 && ch <= 0x5A)
                    || (ch >= 0x61 && ch <= 0x7A)
                    || ch == 0x5F
                    || ch == 0x24
                if isIdent {
                    endOffset += 1
                } else {
                    break
                }
            }
            let len = max(1, endOffset - startOffset)
            return NSRange(location: startOffset, length: min(len, lineEnd - startOffset))
        }

        // No column provided: underline trimmed non-whitespace range of the line.
        var trimStart = rawLineRange.location
        while trimStart < lineEnd {
            let ch = nsString.character(at: trimStart)
            if ch == 0x20 || ch == 0x09 { trimStart += 1 } else { break }
        }
        let len = lineEnd - trimStart
        return len > 0 ? NSRange(location: trimStart, length: len) : nil
    }

    private func utf16Range(forLine line: Int, totalLength: Int) -> NSRange? {
        let index = line - 1
        guard index >= 0 && index < lineStartOffsets.count else { return nil }
        let start = lineStartOffsets[index]
        guard start < totalLength else { return nil }
        let end: Int
        if index + 1 < lineStartOffsets.count {
            end = min(lineStartOffsets[index + 1], totalLength)
        } else {
            end = totalLength
        }
        let length = max(0, end - start)
        return length > 0 ? NSRange(location: start, length: length) : nil
    }

    func oneBasedLineNumber(forUTF16Offset offset: Int) -> Int {
        Self.lineNumber(forUTF16Offset: offset, lineStarts: lineStartOffsets)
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
