//
//  LCStaticLintAnalyzer+LanguageRules.swift
//  LiveContainerSwiftUI
//
//  Language-specific Tier 1 static lint rules for Swift, Objective-C/C/C++,
//  JSON, Property Lists, YAML, and JavaScript/TypeScript/React/Next.js.
//

import Foundation

extension LCStaticLintAnalyzer {
    // MARK: - Swift / Swift 6 Static Rules

    static func lintSwift(
        filePath: String,
        content: String,
        masked: String
    ) -> [LCStudioDiagnostic] {
        var diagnostics: [LCStudioDiagnostic] = []
        let maskedLines = masked.components(separatedBy: "\n")

        var insideProtocolOrStruct = false
        var braceDepth = 0
        var typeScopeExitDepth: Int? = nil

        for (idx, lineText) in maskedLines.enumerated() {
            let lineNo = idx + 1
            let nsLine = lineText as NSString
            let lineRange = NSRange(location: 0, length: nsLine.length)

            let trimmed = lineText.trimmingCharacters(in: .whitespaces)
            let trimmedRange = NSRange(location: 0, length: (trimmed as NSString).length)
            if swiftProtocolOrStructRegex?.firstMatch(in: trimmed, range: trimmedRange) != nil {
                insideProtocolOrStruct = true
                typeScopeExitDepth = braceDepth
            }
            for ch in lineText {
                if ch == "{" { braceDepth += 1 }
                else if ch == "}" {
                    braceDepth = max(0, braceDepth - 1)
                    if let exitDepth = typeScopeExitDepth, braceDepth <= exitDepth {
                        insideProtocolOrStruct = false
                        typeScopeExitDepth = nil
                    }
                }
            }

            // 1. try!
            if let matches = swiftForceTryRegex?.matches(in: lineText, range: lineRange) {
                for m in matches {
                    let col = m.range.location + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: lineNo,
                        column: col,
                        severity: .warning,
                        message: "Avoid force-try `try!`; handle errors with `do/catch` or `try?`.",
                        source: .staticLint,
                        ruleId: "swift.force_try",
                        endLine: lineNo,
                        endColumn: col + m.range.length,
                        quickFixTitle: "Replace with `try?`",
                        quickFixReplacement: "try?"
                    ))
                }
            }

            // 2. Deprecated NavigationView -> NavigationStack quick-fix
            if let matches = swiftNavViewRegex?.matches(in: lineText, range: lineRange) {
                for m in matches {
                    let col = m.range.location + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: lineNo,
                        column: col,
                        severity: .warning,
                        message: "`NavigationView` is deprecated in iOS 16+; migrate to `NavigationStack`.",
                        source: .staticLint,
                        ruleId: "swift.deprecated.navigation_view",
                        endLine: lineNo,
                        endColumn: col + m.range.length,
                        quickFixTitle: "Replace with NavigationStack",
                        quickFixReplacement: "NavigationStack"
                    ))
                }
            }

            // 3. Deprecated UIScreen.main
            if let matches = swiftUIScreenMainRegex?.matches(in: lineText, range: lineRange) {
                for m in matches {
                    let col = m.range.location + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: lineNo,
                        column: col,
                        severity: .warning,
                        message: "`UIScreen.main` is deprecated and breaks multi-window / Stage Manager resizing; use `GeometryReader` or window scene bounds.",
                        source: .staticLint,
                        ruleId: "swift.deprecated.uiscreen_main",
                        endLine: lineNo,
                        endColumn: col + m.range.length
                    ))
                }
            }

            // 4. Legacy 1-argument .onChange(of:)
            if let matches = swiftLegacyOnChangeRegex?.matches(in: lineText, range: lineRange) {
                for m in matches {
                    let col = m.range.location + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: lineNo,
                        column: col,
                        severity: .warning,
                        message: "Single-argument `.onChange(of:)` is deprecated in iOS 17+; use 0-arg or 2-arg `{ _, newValue in }`.",
                        source: .staticLint,
                        ruleId: "swift.deprecated.onchange",
                        endLine: lineNo,
                        endColumn: col + m.range.length
                    ))
                }
            }

            // 5. Strong delegate without weak (only outside structs/protocols, when not already weak/unowned)
            if !insideProtocolOrStruct,
               !lineText.contains("weak "),
               !lineText.contains("unowned "),
               let match = swiftStrongDelegateRegex?.firstMatch(in: lineText, range: lineRange),
               match.numberOfRanges > 1 {
                let varRange = match.range(at: 1)
                let col = varRange.location + 1
                diagnostics.append(LCStudioDiagnostic(
                    filePath: filePath,
                    line: lineNo,
                    column: col,
                    severity: .warning,
                    message: "Delegate property should be declared `weak` to prevent retain cycles.",
                    source: .staticLint,
                    ruleId: "swift.strong_delegate",
                    endLine: lineNo,
                    endColumn: col + varRange.length,
                    quickFixTitle: "Add `weak`",
                    quickFixReplacement: "weak var"
                ))
            }

            // 6. Empty catch {} (single-line)
            if let match = swiftEmptyCatchSingleLineRegex?.firstMatch(in: lineText, range: lineRange) {
                let col = match.range.location + 1
                diagnostics.append(LCStudioDiagnostic(
                    filePath: filePath,
                    line: lineNo,
                    column: col,
                    severity: .warning,
                    message: "Empty `catch` block silently swallows errors.",
                    source: .staticLint,
                    ruleId: "swift.empty_catch",
                    endLine: lineNo,
                    endColumn: col + match.range.length
                ))
            } else if trimmed.hasPrefix("catch"), trimmed.hasSuffix("{"),
                      idx + 1 < maskedLines.count,
                      maskedLines[idx + 1].trimmingCharacters(in: .whitespaces) == "}" {
                let col = (lineText.firstIndex(where: { !$0.isWhitespace }).map { lineText.distance(from: lineText.startIndex, to: $0) + 1 }) ?? 1
                diagnostics.append(LCStudioDiagnostic(
                    filePath: filePath,
                    line: lineNo,
                    column: col,
                    severity: .warning,
                    message: "Empty `catch` block silently swallows errors.",
                    source: .staticLint,
                    ruleId: "swift.empty_catch",
                    endLine: lineNo,
                    endColumn: col + 5
                ))
            }
        }

        // Multi-line block checks: DispatchQueue.*.async & Task.detached capturing self without [weak self]
        let nsMasked = masked as NSString
        var cachedLineStarts: [Int]? = nil

        diagnostics.append(contentsOf: checkSwiftClosureCaptures(
            regex: swiftDispatchRegex,
            filePath: filePath,
            masked: masked,
            nsMasked: nsMasked,
            cachedLineStarts: &cachedLineStarts,
            ruleId: "swift.retain_cycle.dispatch",
            message: "`DispatchQueue.async` closure captures `self` strongly; add `[weak self]` to avoid retain cycles."
        ))

        diagnostics.append(contentsOf: checkSwiftClosureCaptures(
            regex: swiftTaskDetachedRegex,
            filePath: filePath,
            masked: masked,
            nsMasked: nsMasked,
            cachedLineStarts: &cachedLineStarts,
            ruleId: "swift.retain_cycle.task_detached",
            message: "`Task.detached` captures `self` strongly across isolation boundaries; use `[weak self]` or structured concurrency."
        ))

        return diagnostics
    }

    private static func checkSwiftClosureCaptures(
        regex: NSRegularExpression?,
        filePath: String,
        masked: String,
        nsMasked: NSString,
        cachedLineStarts: inout [Int]?,
        ruleId: String,
        message: String
    ) -> [LCStudioDiagnostic] {
        guard let regex else { return [] }
        let fullRange = NSRange(location: 0, length: nsMasked.length)
        let matches = regex.matches(in: masked, range: fullRange)
        guard !matches.isEmpty else { return [] }

        let lineStarts: [Int]
        if let existing = cachedLineStarts {
            lineStarts = existing
        } else {
            let computed = computeLineStarts(nsMasked)
            cachedLineStarts = computed
            lineStarts = computed
        }

        var results: [LCStudioDiagnostic] = []
        for match in matches {
            let braceIndex = NSMaxRange(match.range) - 1
            guard let blockBody = extractBalancedBlock(in: nsMasked, openBraceIndex: braceIndex) else { continue }
            let hasWeakSelf = blockBody.contains("[weak self")
                || blockBody.contains("[unowned self")
                || blockBody.contains("weak self]")
            let bodyRange = NSRange(location: 0, length: (blockBody as NSString).length)
            let usesSelf = swiftSelfDotRegex?.firstMatch(in: blockBody, range: bodyRange) != nil
            if usesSelf && !hasWeakSelf {
                let (line, col) = lineAndColumn(
                    atUTF16Offset: match.range.location,
                    lineStarts: lineStarts,
                    totalLength: nsMasked.length
                )
                results.append(LCStudioDiagnostic(
                    filePath: filePath,
                    line: line,
                    column: col,
                    severity: .warning,
                    message: message,
                    source: .staticLint,
                    ruleId: ruleId,
                    endLine: line,
                    endColumn: col + min(match.range.length, 28)
                ))
            }
        }
        return results
    }

    // MARK: - Objective-C / C / C++ Static Rules

    static func lintCFamily(
        filePath: String,
        content: String,
        masked: String,
        isHeader: Bool,
        isObjC: Bool
    ) -> [LCStudioDiagnostic] {
        var diagnostics: [LCStudioDiagnostic] = []
        let maskedLines = masked.components(separatedBy: "\n")

        if isObjC {
            for (idx, lineText) in maskedLines.enumerated() {
                let lineNo = idx + 1
                let nsLine = lineText as NSString
                let lineRange = NSRange(location: 0, length: nsLine.length)

                // 1. - (id)init -> instancetype
                if let match = objcIdInitRegex?.firstMatch(in: lineText, range: lineRange), match.numberOfRanges > 1 {
                    let idRange = match.range(at: 1)
                    let col = idRange.location + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: lineNo,
                        column: col,
                        severity: .warning,
                        message: "Return `instancetype` instead of `id` from Objective-C initializers.",
                        source: .staticLint,
                        ruleId: "objc.init_instancetype",
                        endLine: lineNo,
                        endColumn: col + idRange.length,
                        quickFixTitle: "Replace with instancetype",
                        quickFixReplacement: "instancetype"
                    ))
                }

                // 2. @property (assign) on ObjC object pointers
                if let match = objcAssignObjRegex?.firstMatch(in: lineText, range: lineRange), match.numberOfRanges > 1 {
                    let assignRange = match.range(at: 1)
                    let col = assignRange.location + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: lineNo,
                        column: col,
                        severity: .warning,
                        message: "`@property (assign)` on an Objective-C object pointer can cause dangling pointers; use `weak` or `strong`.",
                        source: .staticLint,
                        ruleId: "objc.assign_object_property",
                        endLine: lineNo,
                        endColumn: col + assignRange.length,
                        quickFixTitle: "Replace `assign` with `weak`",
                        quickFixReplacement: "weak"
                    ))
                }
            }

            // 3. Objective-C block retain cycles: `^{ ... self. ... }` without `__weak`
            if !isHeader {
                let nsMasked = masked as NSString
                let fullRange = NSRange(location: 0, length: nsMasked.length)
                if let matches = objcBlockRegex?.matches(in: masked, range: fullRange), !matches.isEmpty {
                    let lineStarts = computeLineStarts(nsMasked)
                    for match in matches {
                        let braceIndex = NSMaxRange(match.range) - 1
                        guard let blockBody = extractBalancedBlock(in: nsMasked, openBraceIndex: braceIndex) else { continue }
                        let bodyRange = NSRange(location: 0, length: (blockBody as NSString).length)
                        let referencesSelf = objcSelfRefRegex?.firstMatch(in: blockBody, range: bodyRange) != nil
                        if !referencesSelf { continue }

                        // Look back up to 350 UTF-16 chars for `__weak` declaration
                        let lookbackStart = max(0, match.range.location - 350)
                        let contextBefore = nsMasked.substring(
                            with: NSRange(location: lookbackStart, length: match.range.location - lookbackStart)
                        )
                        if !contextBefore.contains("__weak") && !blockBody.contains("weakSelf") {
                            let (line, col) = lineAndColumn(
                                atUTF16Offset: match.range.location,
                                lineStarts: lineStarts,
                                totalLength: nsMasked.length
                            )
                            diagnostics.append(LCStudioDiagnostic(
                                filePath: filePath,
                                line: line,
                                column: col,
                                severity: .warning,
                                message: "Objective-C block captures `self` strongly; declare `__weak typeof(self) weakSelf = self;` before the block.",
                                source: .staticLint,
                                ruleId: "objc.retain_cycle.block",
                                endLine: line,
                                endColumn: col + max(2, min(match.range.length, 16))
                            ))
                        }
                    }
                }
            }

            // 4. Missing NS_ASSUME_NONNULL_BEGIN/END in Objective-C .h headers
            if isHeader {
                let hasObjCDecl = masked.contains("@interface") || masked.contains("@protocol")
                let hasNonnullBegin = masked.contains("NS_ASSUME_NONNULL_BEGIN")
                let hasNonnullEnd = masked.contains("NS_ASSUME_NONNULL_END")
                if hasObjCDecl && (!hasNonnullBegin || !hasNonnullEnd) {
                    let declLine = (maskedLines.firstIndex { $0.contains("@interface") || $0.contains("@protocol") } ?? 0) + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: declLine,
                        column: 1,
                        severity: .note,
                        message: "Objective-C header is missing `NS_ASSUME_NONNULL_BEGIN` / `NS_ASSUME_NONNULL_END` nullability audit annotations.",
                        source: .staticLint,
                        ruleId: "objc.missing_nonnull_audit",
                        endLine: declLine,
                        endColumn: 11
                    ))
                }
            }
        }

        return diagnostics
    }

    // MARK: - JSON / Plist / YAML Validators

    static func lintJSON(filePath: String, content: String) -> [LCStudioDiagnostic] {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let data = Data(content.utf8)
        do {
            _ = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
            return []
        } catch let error as NSError {
            var line = 1
            var col = 1
            let debugDesc = (error.userInfo[NSDebugDescriptionErrorKey] as? String) ?? error.localizedDescription

            if let lineCol = parseLineCol(from: debugDesc) {
                line = lineCol.line
                col = lineCol.col
            } else if let charIndex = error.userInfo["NSJSONSerializationErrorIndex"] as? Int {
                let nsStr = content as NSString
                let clamped = max(0, min(charIndex, max(0, nsStr.length - 1)))
                let lineStarts = computeLineStarts(nsStr)
                let pos = lineAndColumn(atUTF16Offset: clamped, lineStarts: lineStarts, totalLength: nsStr.length)
                line = pos.line
                col = pos.col
            }

            return [LCStudioDiagnostic(
                filePath: filePath,
                line: line,
                column: col,
                severity: .error,
                message: "Invalid JSON: \(debugDesc)",
                source: .staticLint,
                ruleId: "json.syntax",
                endLine: line,
                endColumn: col + 1
            )]
        }
    }

    static func lintPlist(filePath: String, content: String) -> [LCStudioDiagnostic] {
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let data = Data(content.utf8)
        do {
            _ = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            return []
        } catch let error as NSError {
            let desc = (error.userInfo[NSDebugDescriptionErrorKey] as? String) ?? error.localizedDescription
            let line = parseLineNumber(from: desc) ?? 1
            return [LCStudioDiagnostic(
                filePath: filePath,
                line: line,
                column: 1,
                severity: .error,
                message: "Invalid Property List: \(desc)",
                source: .staticLint,
                ruleId: "plist.syntax",
                endLine: line,
                endColumn: 2
            )]
        }
    }

    static func lintYAML(filePath: String, content: String) -> [LCStudioDiagnostic] {
        var diagnostics: [LCStudioDiagnostic] = []
        let lines = content.components(separatedBy: "\n")
        var blockScalarIndent: Int? = nil

        for (idx, lineText) in lines.enumerated() {
            let lineNo = idx + 1
            let trimmed = lineText.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            // Track leading whitespace & tab indentation
            var leadingSpaces = 0
            var firstTabCol: Int? = nil
            var tabRunLength = 0
            for (cIdx, ch) in lineText.enumerated() {
                if ch == " " {
                    leadingSpaces += 1
                } else if ch == "\t" {
                    if firstTabCol == nil { firstTabCol = cIdx + 1 }
                    tabRunLength += 1
                } else {
                    break
                }
            }

            if let tabCol = firstTabCol {
                diagnostics.append(LCStudioDiagnostic(
                    filePath: filePath,
                    line: lineNo,
                    column: tabCol,
                    severity: .error,
                    message: "YAML forbids tab characters for indentation; use spaces instead.",
                    source: .staticLint,
                    ruleId: "yaml.tab_indent",
                    endLine: lineNo,
                    endColumn: tabCol + tabRunLength,
                    quickFixTitle: "Replace tab with spaces",
                    quickFixReplacement: String(repeating: "  ", count: tabRunLength)
                ))
            }

            // Skip lines inside a multiline block scalar (`|` or `>`)
            if let blockIndent = blockScalarIndent {
                if leadingSpaces > blockIndent {
                    continue
                } else {
                    blockScalarIndent = nil
                }
            }

            if trimmed.hasSuffix("|") || trimmed.hasSuffix(">")
                || trimmed.hasSuffix("|-") || trimmed.hasSuffix(">-")
                || trimmed.hasSuffix("|+") || trimmed.hasSuffix(">+") {
                blockScalarIndent = leadingSpaces
                continue
            }

            if trimmed == "---" || trimmed == "..."
                || trimmed.hasPrefix("-")
                || trimmed.hasPrefix("[") || trimmed.hasPrefix("]")
                || trimmed.hasPrefix("{") || trimmed.hasPrefix("}") {
                continue
            }

            // Check missing colon on mapping lines (outside quotes/comments)
            let beforeComment = trimmed.components(separatedBy: " #").first ?? trimmed
            if !beforeComment.contains(":") {
                let startCol = leadingSpaces + 1
                diagnostics.append(LCStudioDiagnostic(
                    filePath: filePath,
                    line: lineNo,
                    column: startCol,
                    severity: .warning,
                    message: "Expected `:` in YAML mapping entry.",
                    source: .staticLint,
                    ruleId: "yaml.missing_colon",
                    endLine: lineNo,
                    endColumn: startCol + max(1, beforeComment.count)
                ))
            }
        }
        return diagnostics
    }

    // MARK: - JS / TS / JSX / TSX / React / Next.js Rules

    static func lintJSTS(
        filePath: String,
        content: String,
        masked: String
    ) -> [LCStudioDiagnostic] {
        var diagnostics: [LCStudioDiagnostic] = []
        let maskedLines = masked.components(separatedBy: "\n")

        var firstHookLocation: (line: Int, col: Int, length: Int, name: String)? = nil

        for (idx, lineText) in maskedLines.enumerated() {
            let lineNo = idx + 1
            let nsLine = lineText as NSString
            let lineRange = NSRange(location: 0, length: nsLine.length)

            // 1. Loose == / != (excluding comparisons with `null`)
            if let matches = jsLooseEqRegex?.matches(in: lineText, range: lineRange) {
                for m in matches {
                    let op = nsLine.substring(with: m.range(at: 1))
                    let beforeStart = max(0, m.range.location - 12)
                    let beforeSlice = nsLine.substring(with: NSRange(location: beforeStart, length: m.range.location - beforeStart))
                    let afterStart = NSMaxRange(m.range)
                    let afterLen = min(12, nsLine.length - afterStart)
                    let afterSlice = afterLen > 0 ? nsLine.substring(with: NSRange(location: afterStart, length: afterLen)) : ""

                    let beforeRange = NSRange(location: 0, length: (beforeSlice as NSString).length)
                    let afterRange = NSRange(location: 0, length: (afterSlice as NSString).length)
                    let comparesNull = jsNullBeforeRegex?.firstMatch(in: beforeSlice, range: beforeRange) != nil
                        || jsNullAfterRegex?.firstMatch(in: afterSlice, range: afterRange) != nil
                    if comparesNull { continue }

                    let strictOp = op == "==" ? "===" : "!=="
                    let col = m.range.location + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: lineNo,
                        column: col,
                        severity: .warning,
                        message: "Use strict equality `\(strictOp)` instead of loose `\(op)`.",
                        source: .staticLint,
                        ruleId: "js.loose_equality",
                        endLine: lineNo,
                        endColumn: col + m.range.length,
                        quickFixTitle: "Replace with `\(strictOp)`",
                        quickFixReplacement: strictOp
                    ))
                }
            }

            // 2. var declarations
            if let matches = jsVarDeclRegex?.matches(in: lineText, range: lineRange) {
                for m in matches where m.numberOfRanges > 1 {
                    let varRange = m.range(at: 1)
                    let col = varRange.location + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: lineNo,
                        column: col,
                        severity: .warning,
                        message: "Avoid `var` declarations; use `const` or `let` for block scoping.",
                        source: .staticLint,
                        ruleId: "js.no_var",
                        endLine: lineNo,
                        endColumn: col + varRange.length,
                        quickFixTitle: "Replace `var` with `let`",
                        quickFixReplacement: "let"
                    ))
                }
            }

            // 3. useEffect(async ...)
            if let matches = reactAsyncUseEffectRegex?.matches(in: lineText, range: lineRange) {
                for m in matches {
                    let col = m.range.location + 1
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: lineNo,
                        column: col,
                        severity: .error,
                        message: "`useEffect` callback should not be `async`; define and invoke an async helper inside the effect.",
                        source: .staticLint,
                        ruleId: "react.async_use_effect",
                        endLine: lineNo,
                        endColumn: col + m.range.length
                    ))
                }
            }

            // 4. Track first client React hook for Next.js App Router `'use client'` check
            if firstHookLocation == nil,
               let match = reactHookRegex?.firstMatch(in: lineText, range: lineRange),
               match.numberOfRanges > 1 {
                let hookRange = match.range(at: 1)
                firstHookLocation = (
                    line: lineNo,
                    col: hookRange.location + 1,
                    length: hookRange.length,
                    name: nsLine.substring(with: hookRange)
                )
            }
        }

        // Next.js App Router missing `'use client'` directive
        let lowerPath = filePath.lowercased()
        let isNextAppRouterFile = lowerPath.hasPrefix("app/")
            || lowerPath.hasPrefix("src/app/")
            || lowerPath.contains("/app/")
        if isNextAppRouterFile, let hook = firstHookLocation {
            let leadingLines = content.components(separatedBy: "\n").prefix(12)
            let hasUseClient = leadingLines.contains { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return trimmed == "'use client'"
                    || trimmed == "'use client';"
                    || trimmed == "\"use client\""
                    || trimmed == "\"use client\";"
            }
            if !hasUseClient {
                diagnostics.append(LCStudioDiagnostic(
                    filePath: filePath,
                    line: 1,
                    column: 1,
                    severity: .error,
                    message: "React hook `\(hook.name)` (line \(hook.line)) in a Next.js App Router component requires `'use client'` at the top of the file.",
                    source: .staticLint,
                    ruleId: "nextjs.missing_use_client",
                    endLine: 1,
                    endColumn: 1,
                    quickFixTitle: "Add `'use client'` directive",
                    quickFixReplacement: "'use client';\n\n"
                ))
            }
        }

        return diagnostics
    }

}
