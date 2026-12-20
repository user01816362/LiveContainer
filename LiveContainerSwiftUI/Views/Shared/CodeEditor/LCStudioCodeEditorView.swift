//
//  LCStudioCodeEditorView.swift
//  LiveContainerSwiftUI
//
//  Native UITextView-backed code editor for LiveContainer Studio IDE:
//  adaptive Dark/Light syntax highlighting, synchronized line-number gutter
//  with inline error/warning dots and line tinting, smooth jump-to-line,
//  hardware-keyboard-aware coding accessory bar with native Find & Replace,
//  and read-only lock while the AI Agent is modifying workspace files.
//

import SwiftUI
import UIKit

// MARK: - SwiftUI Wrapper

struct LCStudioCodeEditorView: View {
    @Binding var text: String
    let filePath: String
    let diagnostics: [LCStudioDiagnostic]
    @Binding var jumpToLine: Int?
    let isEditable: Bool
    var readOnlyLabel: String = "Agent Editing — Read Only"
    var isDiagnosticsStale: Bool = false
    var onSaveShortcut: (() -> Void)? = nil
    var onBeginEditing: (() -> Void)? = nil
    var onAskAgentSelection: ((String, Int, Int) -> Void)? = nil
    var onInspectLineDiagnostics: ((Int, [LCStudioDiagnostic]) -> Void)? = nil

    var body: some View {
        LCCodeTextViewRepresentable(
            text: $text,
            filePath: filePath,
            diagnostics: diagnostics,
            jumpToLine: $jumpToLine,
            isEditable: isEditable,
            isDiagnosticsStale: isDiagnosticsStale,
            onSaveShortcut: onSaveShortcut,
            onBeginEditing: onBeginEditing,
            onAskAgentSelection: onAskAgentSelection,
            onInspectLineDiagnostics: onInspectLineDiagnostics
        )
        .overlay(alignment: .topTrailing) {
            if !isEditable {
                LCStudioReadOnlyPill(label: readOnlyLabel)
                    .padding(.top, 10)
                    .padding(.trailing, 12)
                    .transition(.opacity)
            }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct LCStudioReadOnlyPill: View {
    let label: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "lock.fill")
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
            Text(label)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(.orange)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .glassEffect(.regular, in: .capsule)
        .accessibilityLabel(label)
    }
}

// MARK: - UIViewRepresentable Bridge

private struct LCCodeTextViewRepresentable: UIViewRepresentable {
    @Binding var text: String
    let filePath: String
    let diagnostics: [LCStudioDiagnostic]
    @Binding var jumpToLine: Int?
    let isEditable: Bool
    let isDiagnosticsStale: Bool
    let onSaveShortcut: (() -> Void)?
    let onBeginEditing: (() -> Void)?
    let onAskAgentSelection: ((String, Int, Int) -> Void)?
    let onInspectLineDiagnostics: ((Int, [LCStudioDiagnostic]) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> LCCodeTextView {
        let textView = LCCodeTextView()
        textView.topEdgeEffect.style = .soft
        textView.delegate = context.coordinator
        textView.language = LCCodeSyntaxLanguage.detect(from: filePath)
        textView.isEditable = isEditable
        textView.onSaveShortcut = onSaveShortcut
        textView.onInspectLineDiagnostics = onInspectLineDiagnostics
        textView.text = text
        textView.markNeedsFullFontPass()
        textView.updateDiagnostics(diagnostics, isStale: isDiagnosticsStale, applyHighlight: false)
        textView.accessibilityLabel = "Code editor for \((filePath as NSString).lastPathComponent)"
        textView.prepareLineMetricsWithoutHighlighting()
        if let initialJumpLine = jumpToLine {
            textView.jumpTo(line: initialJumpLine, applyHighlight: false)
            let coordinator = context.coordinator
            Task { @MainActor in
                coordinator.clearJumpToLineIfMatching(initialJumpLine)
            }
        }
        textView.applySyntaxHighlightingNow()
        textView.updateInputAccessoryVisibility()
        return textView
    }

    func updateUIView(_ uiView: LCCodeTextView, context: Context) {
        context.coordinator.parent = self
        uiView.onSaveShortcut = onSaveShortcut
        uiView.onInspectLineDiagnostics = onInspectLineDiagnostics

        let detectedLanguage = LCCodeSyntaxLanguage.detect(from: filePath)
        let languageChanged = uiView.language != detectedLanguage
        if languageChanged {
            uiView.language = detectedLanguage
        }

        if uiView.isEditable != isEditable {
            uiView.isEditable = isEditable
            if !isEditable && uiView.isFirstResponder {
                uiView.resignFirstResponder()
            }
            uiView.updateInputAccessoryVisibility()
        }

        let diagnosticsChanged = uiView.diagnostics != diagnostics || uiView.isDiagnosticsStale != isDiagnosticsStale
        if diagnosticsChanged {
            uiView.updateDiagnostics(diagnostics, isStale: isDiagnosticsStale, applyHighlight: false)
        }

        let isFileSwitch = context.coordinator.lastFilePath != filePath
        context.coordinator.lastFilePath = filePath
        uiView.accessibilityLabel = "Code editor for \((filePath as NSString).lastPathComponent)\(isEditable ? "" : ", read only")"

        var needsHighlightPass = languageChanged || diagnosticsChanged

        if uiView.text != text && uiView.markedTextRange == nil {
            context.coordinator.isUpdatingFromSwiftUI = true
            let previousSelection = uiView.selectedRange
            let previousOffset = uiView.contentOffset
            uiView.text = text
            uiView.markNeedsFullFontPass()
            uiView.prepareLineMetricsWithoutHighlighting()

            if isFileSwitch {
                uiView.selectedRange = NSRange(location: 0, length: 0)
                uiView.setContentOffset(CGPoint(x: 0, y: -uiView.adjustedContentInset.top), animated: false)
            } else {
                let maxLen = (text as NSString).length
                let safeLoc = min(previousSelection.location, maxLen)
                let safeLen = min(previousSelection.length, max(0, maxLen - safeLoc))
                uiView.selectedRange = NSRange(location: safeLoc, length: safeLen)
                uiView.setContentOffset(previousOffset, animated: false)
            }
            context.coordinator.isUpdatingFromSwiftUI = false
            needsHighlightPass = true
        }

        if let targetLine = jumpToLine {
            uiView.jumpTo(line: targetLine, applyHighlight: false)
            needsHighlightPass = true
            let coordinator = context.coordinator
            Task { @MainActor in
                coordinator.clearJumpToLineIfMatching(targetLine)
            }
        }

        if needsHighlightPass {
            uiView.applySyntaxHighlightingNow()
            uiView.syncGutterFrame()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: LCCodeTextViewRepresentable
        var isUpdatingFromSwiftUI = false
        var lastFilePath: String = ""

        init(parent: LCCodeTextViewRepresentable) {
            self.parent = parent
            self.lastFilePath = parent.filePath
        }

        func clearJumpToLineIfMatching(_ line: Int) {
            if parent.jumpToLine == line {
                parent.jumpToLine = nil
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.onBeginEditing?()
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isUpdatingFromSwiftUI, let codeView = textView as? LCCodeTextView else { return }
            let updatedText = codeView.text ?? ""
            if parent.text != updatedText {
                parent.text = updatedText
            }
            // Wait until IME composition commits before mutating textStorage attributes.
            if codeView.markedTextRange == nil {
                codeView.refreshAfterTextMutation(immediate: false)
            } else {
                codeView.syncGutterFrame()
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard let codeView = textView as? LCCodeTextView else { return }
            codeView.updateCursorLine()
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            guard let codeView = scrollView as? LCCodeTextView else { return }
            codeView.syncGutterFrame()
        }

        private static let autoClosingPairs: [String: String] = [
            "(": ")",
            "{": "}",
            "[": "]",
            "\"": "\""
        ]

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText text: String
        ) -> Bool {
            guard textView.markedTextRange == nil,
                  let codeView = textView as? LCCodeTextView else {
                return true
            }

            // Character-pair auto-closing for `(`, `{`, `[`, `"` when typing a single opening char.
            if codeView.isEditable, text.count == 1, let closing = Self.autoClosingPairs[text] {
                let nsString = (codeView.text ?? "") as NSString
                // Avoid auto-closing escaped quotes (`\"`).
                if text == "\"", range.location > 0, range.location <= nsString.length,
                   nsString.character(at: range.location - 1) == 0x5C {
                    return true
                }
                if range.length > 0, NSMaxRange(range) <= nsString.length,
                   let targetRange = codeView.selectedTextRange {
                    let inner = nsString.substring(with: range)
                    codeView.replace(targetRange, withText: text + inner + closing)
                    codeView.selectedRange = NSRange(location: range.location + 1, length: range.length)
                    return false
                } else if range.length == 0 {
                    codeView.insertText(text + closing)
                    codeView.selectedRange = NSRange(location: range.location + 1, length: 0)
                    return false
                }
            }

            guard text == "\n" else {
                return true
            }

            // Preserve leading whitespace indentation on Return, plus extra indent after `{`.
            let nsString = (codeView.text ?? "") as NSString
            guard range.location <= nsString.length else { return true }
            let lineRange = nsString.lineRange(for: NSRange(location: range.location, length: 0))
            let currentLine = nsString.substring(with: lineRange)
            var indent = ""
            for ch in currentLine {
                if ch == " " || ch == "\t" {
                    indent.append(ch)
                } else {
                    break
                }
            }

            let prefixBeforeCursor = nsString.substring(
                with: NSRange(location: lineRange.location, length: max(0, range.location - lineRange.location))
            ).trimmingCharacters(in: .whitespaces)
            if prefixBeforeCursor.hasSuffix("{") || prefixBeforeCursor.hasSuffix(":") {
                indent += "    "
            }

            if !indent.isEmpty {
                codeView.insertText("\n" + indent)
                return false
            }
            return true
        }

        func textView(
            _ textView: UITextView,
            editMenuForTextIn range: NSRange,
            suggestedActions: [UIMenuElement]
        ) -> UIMenu? {
            guard range.length > 0,
                  let onAskAgentSelection = parent.onAskAgentSelection,
                  let codeView = textView as? LCCodeTextView else {
                return UIMenu(children: suggestedActions)
            }
            let nsString = (codeView.text ?? "") as NSString
            guard NSMaxRange(range) <= nsString.length else {
                return UIMenu(children: suggestedActions)
            }
            let selectedText = nsString.substring(with: range)
            let startLine = codeView.oneBasedLineNumber(forUTF16Offset: range.location)
            let endOffset = max(range.location, NSMaxRange(range) - 1)
            let endLine = codeView.oneBasedLineNumber(forUTF16Offset: endOffset)

            let askAction = UIAction(
                title: "Ask Agent",
                image: UIImage(systemName: "sparkles")
            ) { _ in
                onAskAgentSelection(selectedText, startLine, endLine)
            }
            return UIMenu(children: [askAction] + suggestedActions)
        }
    }
}
