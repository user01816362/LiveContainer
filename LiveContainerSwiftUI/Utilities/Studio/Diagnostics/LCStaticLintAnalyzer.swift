//
//  LCStaticLintAnalyzer.swift
//  LiveContainerSwiftUI
//
//  Tier 1 zero-compiler-cost static lint analyzer: language detection,
//  comment/string-aware structural delimiter & quote scanner, hoisted regex
//  tables, and UTF-16 text position utilities.
//

import Foundation

// MARK: - Tier 1 Static Lint Analyzer (Zero Compiler Cost, Nonisolated)

enum LCStaticLintAnalyzer {
    // Hoisted constant NSRegularExpression instances
    static let swiftForceTryRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\btry!"#)
    static let swiftNavViewRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\bNavigationView\b"#)
    static let swiftUIScreenMainRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\bUIScreen\.main\b"#)
    static let swiftStrongDelegateRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\s*(?:(?:public|internal|fileprivate|private|open)\s+)?(var)\s+[A-Za-z_]*[Dd](?:elegate|ataSource)\s*:"#
    )
    static let swiftLegacyOnChangeRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\.onChange\s*\(\s*of\s*:[^)]*\)\s*\{\s*[A-Za-z_][A-Za-z0-9_]*\s+in\b"#
    )
    static let swiftEmptyCatchSingleLineRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\bcatch\b[^{]*\{\s*\}"#
    )
    static let swiftProtocolOrStructRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b(?:protocol|struct)\s+[A-Za-z_]"#
    )
    static let swiftDispatchRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"DispatchQueue\.[A-Za-z0-9_().]+\.async(?:After)?\b[^{;\n]*\{"#
    )
    static let swiftTaskDetachedRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"Task\.detached\b[^{;\n]*\{"#
    )
    static let swiftSelfDotRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\bself\."#)

    static let objcIdInitRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"-\s*\(\s*(id)\s*\)\s*init\b"#
    )
    static let objcAssignObjRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"@property\s*\([^)]*\b(assign)\b[^)]*\)\s*(?:[A-Za-z_][A-Za-z0-9_]*\s*(?:<[^>]+>)?\s*\*|id\b)"#
    )
    static let objcBlockRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\^(?:\s*\([^)]*\))?\s*\{"#
    )
    static let objcSelfRefRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\bself\.|\[\s*self\b"#
    )

    static let jsLooseEqRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![=!])(==|!=)(?!=)"#
    )
    static let jsNullBeforeRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\bnull\s*$"#)
    static let jsNullAfterRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"^\s*null\b"#)
    static let jsVarDeclRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b(var)\s+[A-Za-z_$]"#
    )
    static let reactAsyncUseEffectRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\buseEffect\s*\(\s*async\b"#
    )
    static let reactHookRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b(useState|useEffect|useRef)\s*(?:<[^>]+>)?\s*\("#
    )

    private static let lineColErrorRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"line\s+(\d+),\s*column\s+(\d+)"#,
        options: .caseInsensitive
    )
    private static let lineNumberErrorRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"line\s+(\d+)"#,
        options: .caseInsensitive
    )

    private enum LanguageFamily {
        case swift
        case cFamily(isHeader: Bool, isObjC: Bool)
        case json
        case plist
        case yaml
        case jsTs(isTS: Bool, isJSX: Bool)
        case python
        case other
    }

    static func analyze(filePath: String, content: String) -> [LCStudioDiagnostic] {
        // Guard very large generated files (> 250 KB) to keep Tier 1 instant.
        guard content.utf8.count <= 250_000 else { return [] }

        let ext = (filePath as NSString).pathExtension.lowercased()
        let family = detectLanguage(ext: ext)
        var diagnostics: [LCStudioDiagnostic] = []

        switch family {
        case .swift:
            let scan = scanStructure(content: content, style: .swift, filePath: filePath)
            diagnostics.append(contentsOf: scan.diagnostics)
            diagnostics.append(contentsOf: lintSwift(filePath: filePath, content: content, masked: scan.maskedCode))

        case .cFamily(let isHeader, let isObjC):
            let scan = scanStructure(content: content, style: .cFamily, filePath: filePath)
            diagnostics.append(contentsOf: scan.diagnostics)
            diagnostics.append(contentsOf: lintCFamily(
                filePath: filePath,
                content: content,
                masked: scan.maskedCode,
                isHeader: isHeader,
                isObjC: isObjC
            ))

        case .json:
            diagnostics.append(contentsOf: lintJSON(filePath: filePath, content: content))

        case .plist:
            diagnostics.append(contentsOf: lintPlist(filePath: filePath, content: content))

        case .yaml:
            diagnostics.append(contentsOf: lintYAML(filePath: filePath, content: content))

        case .jsTs:
            let scan = scanStructure(content: content, style: .jsTs, filePath: filePath)
            diagnostics.append(contentsOf: scan.diagnostics)
            diagnostics.append(contentsOf: lintJSTS(filePath: filePath, content: content, masked: scan.maskedCode))

        case .python:
            let scan = scanStructure(content: content, style: .python, filePath: filePath)
            diagnostics.append(contentsOf: scan.diagnostics)

        case .other:
            break
        }

        return diagnostics
    }

    private static func detectLanguage(ext: String) -> LanguageFamily {
        switch ext {
        case "swift":
            return .swift
        case "h":
            return .cFamily(isHeader: true, isObjC: true)
        case "m", "mm":
            return .cFamily(isHeader: false, isObjC: true)
        case "c", "cc", "cpp", "cxx", "hpp":
            return .cFamily(isHeader: ext == "hpp", isObjC: false)
        case "json":
            return .json
        case "plist", "entitlements":
            return .plist
        case "yml", "yaml":
            return .yaml
        case "ts":
            return .jsTs(isTS: true, isJSX: false)
        case "tsx":
            return .jsTs(isTS: true, isJSX: true)
        case "js", "mjs", "cjs":
            return .jsTs(isTS: false, isJSX: false)
        case "jsx":
            return .jsTs(isTS: false, isJSX: true)
        case "py":
            return .python
        default:
            return .other
        }
    }

    // MARK: - Comment/String-Aware Structural Delimiter & Quote Scanner

    private enum LexStyle {
        case swift
        case cFamily
        case jsTs
        case python
    }

    private struct StructureScanResult {
        /// Same line/column layout as input, with comments and string contents replaced by spaces
        /// so line-based regex rules never fire inside comments or string literals.
        let maskedCode: String
        let diagnostics: [LCStudioDiagnostic]
    }

    private struct OpenDelimiter {
        let char: UInt8
        let line: Int
        let column: Int
    }

    private static func scanStructure(
        content: String,
        style: LexStyle,
        filePath: String
    ) -> StructureScanResult {
        let scalars = Array(content.unicodeScalars)
        let count = scalars.count
        var masked: [UnicodeScalar] = []
        masked.reserveCapacity(count)

        var stack: [OpenDelimiter] = []
        var diagnostics: [LCStudioDiagnostic] = []

        var i = 0
        var line = 1
        var col = 1

        func advance(_ n: Int = 1, emitMasked: Bool = false) {
            for _ in 0..<n where i < count {
                let s = scalars[i]
                if s == "\n" {
                    masked.append("\n")
                    line += 1
                    col = 1
                } else {
                    masked.append(emitMasked ? s : " ")
                    col += 1
                }
                i += 1
            }
        }

        while i < count {
            let s = scalars[i]
            let next: UnicodeScalar? = (i + 1 < count) ? scalars[i + 1] : nil
            let next2: UnicodeScalar? = (i + 2 < count) ? scalars[i + 2] : nil

            // 1. Line comments
            if (style == .swift || style == .cFamily || style == .jsTs), s == "/", next == "/" {
                while i < count && scalars[i] != "\n" {
                    advance(1, emitMasked: false)
                }
                continue
            }
            if style == .python, s == "#" {
                while i < count && scalars[i] != "\n" {
                    advance(1, emitMasked: false)
                }
                continue
            }

            // 2. Block comments (nested for Swift)
            if (style == .swift || style == .cFamily || style == .jsTs), s == "/", next == "*" {
                let startLine = line
                let startCol = col
                var depth = 1
                advance(2, emitMasked: false)
                while i < count && depth > 0 {
                    if style == .swift, scalars[i] == "/", i + 1 < count, scalars[i + 1] == "*" {
                        depth += 1
                        advance(2, emitMasked: false)
                    } else if scalars[i] == "*", i + 1 < count, scalars[i + 1] == "/" {
                        depth -= 1
                        advance(2, emitMasked: false)
                    } else {
                        advance(1, emitMasked: false)
                    }
                }
                if depth > 0 {
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: startLine,
                        column: startCol,
                        severity: .error,
                        message: "Unterminated block comment `/*`",
                        source: .staticLint,
                        ruleId: "syntax.unclosed_comment",
                        endLine: startLine,
                        endColumn: startCol + 2
                    ))
                }
                continue
            }

            // 3. Swift raw strings `#"..."#` and triple-quoted strings `"""..."""`
            if style == .swift, s == "#", next == "\"" {
                let startLine = line
                let startCol = col
                let isTriple = (i + 3 < count && scalars[i + 2] == "\"" && scalars[i + 3] == "\"")
                advance(isTriple ? 4 : 2, emitMasked: false)
                var closed = false
                while i < count {
                    if isTriple {
                        if scalars[i] == "\"", i + 3 < count,
                           scalars[i + 1] == "\"", scalars[i + 2] == "\"", scalars[i + 3] == "#" {
                            advance(4, emitMasked: false)
                            closed = true
                            break
                        }
                        advance(1, emitMasked: false)
                    } else {
                        if scalars[i] == "\n" { break }
                        if scalars[i] == "\"", i + 1 < count, scalars[i + 1] == "#" {
                            advance(2, emitMasked: false)
                            closed = true
                            break
                        }
                        advance(1, emitMasked: false)
                    }
                }
                if !closed {
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: startLine,
                        column: startCol,
                        severity: .error,
                        message: "Unterminated raw string literal",
                        source: .staticLint,
                        ruleId: "syntax.unclosed_string",
                        endLine: startLine,
                        endColumn: startCol + 2
                    ))
                }
                continue
            }

            // 4. Triple-quoted strings (Swift `"""`, Python `"""` / `'''`)
            if (style == .swift && s == "\"" && next == "\"" && next2 == "\"")
                || (style == .python && ((s == "\"" && next == "\"" && next2 == "\"") || (s == "'" && next == "'" && next2 == "'"))) {
                let quote = s
                let startLine = line
                let startCol = col
                advance(3, emitMasked: false)
                var closed = false
                while i < count {
                    if scalars[i] == "\\" {
                        advance(min(2, count - i), emitMasked: false)
                        continue
                    }
                    if scalars[i] == quote, i + 2 < count, scalars[i + 1] == quote, scalars[i + 2] == quote {
                        advance(3, emitMasked: false)
                        closed = true
                        break
                    }
                    advance(1, emitMasked: false)
                }
                if !closed {
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: startLine,
                        column: startCol,
                        severity: .error,
                        message: "Unterminated multiline string literal",
                        source: .staticLint,
                        ruleId: "syntax.unclosed_string",
                        endLine: startLine,
                        endColumn: startCol + 3
                    ))
                }
                continue
            }

            // 5. JS/TS template literals `` `...` `` (allowing multiline & `${...}` interpolation)
            if style == .jsTs, s == "`" {
                let startLine = line
                let startCol = col
                advance(1, emitMasked: false)
                var closed = false
                var interpBraceDepth = 0
                while i < count {
                    let ch = scalars[i]
                    if ch == "\\" {
                        advance(min(2, count - i), emitMasked: false)
                        continue
                    }
                    if interpBraceDepth == 0 && ch == "$" && i + 1 < count && scalars[i + 1] == "{" {
                        interpBraceDepth = 1
                        advance(2, emitMasked: false)
                        continue
                    }
                    if interpBraceDepth > 0 {
                        if ch == "{" { interpBraceDepth += 1 }
                        else if ch == "}" { interpBraceDepth -= 1 }
                        advance(1, emitMasked: false)
                        continue
                    }
                    if ch == "`" {
                        advance(1, emitMasked: false)
                        closed = true
                        break
                    }
                    advance(1, emitMasked: false)
                }
                if !closed {
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: startLine,
                        column: startCol,
                        severity: .error,
                        message: "Unterminated template literal `` ` ``",
                        source: .staticLint,
                        ruleId: "syntax.unclosed_string",
                        endLine: startLine,
                        endColumn: startCol + 1
                    ))
                }
                continue
            }

            // 6. Standard single-line string / char literals (`"..."`, `'...'`)
            let isStringQuote: Bool = {
                if s == "\"" { return true }
                if s == "'" && (style == .cFamily || style == .jsTs || style == .python) { return true }
                return false
            }()
            if isStringQuote {
                let quote = s
                let startLine = line
                let startCol = col
                advance(1, emitMasked: false)
                var closed = false
                var swiftInterpDepth = 0

                while i < count {
                    let ch = scalars[i]
                    if ch == "\n" {
                        break
                    }
                    if ch == "\\" {
                        if style == .swift && quote == "\"" && i + 1 < count && scalars[i + 1] == "(" {
                            swiftInterpDepth += 1
                            advance(2, emitMasked: false)
                            continue
                        }
                        if i + 1 < count && scalars[i + 1] != "\n" {
                            advance(2, emitMasked: false)
                            continue
                        }
                    }
                    if swiftInterpDepth > 0 {
                        if ch == "(" {
                            swiftInterpDepth += 1
                        } else if ch == ")" {
                            swiftInterpDepth -= 1
                        } else if ch == "\"" {
                            // Nested string inside Swift interpolation `\(foo("bar"))`
                            advance(1, emitMasked: false)
                            while i < count && scalars[i] != "\n" {
                                if scalars[i] == "\\" && i + 1 < count && scalars[i + 1] != "\n" {
                                    advance(2, emitMasked: false)
                                    continue
                                }
                                if scalars[i] == "\"" {
                                    advance(1, emitMasked: false)
                                    break
                                }
                                advance(1, emitMasked: false)
                            }
                            continue
                        }
                        advance(1, emitMasked: false)
                        continue
                    }
                    if ch == quote {
                        advance(1, emitMasked: false)
                        closed = true
                        break
                    }
                    advance(1, emitMasked: false)
                }

                if !closed {
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: startLine,
                        column: startCol,
                        severity: .error,
                        message: "Unterminated string literal `\(quote)`",
                        source: .staticLint,
                        ruleId: "syntax.unclosed_string",
                        endLine: startLine,
                        endColumn: startCol + 1
                    ))
                }
                continue
            }

            // 7. Delimiters: (), {}, []
            if s == "(" || s == "{" || s == "[" {
                stack.append(OpenDelimiter(char: UInt8(s.value), line: line, column: col))
                advance(1, emitMasked: true)
                continue
            }
            if s == ")" || s == "}" || s == "]" {
                let expectedOpen: UInt8 = (s == ")") ? 0x28 : ((s == "}") ? 0x7B : 0x5B)
                let closeLine = line
                let closeCol = col
                if let top = stack.last, top.char == expectedOpen {
                    stack.removeLast()
                } else if let matchIdx = stack.lastIndex(where: { $0.char == expectedOpen }) {
                    let unclosed = stack.last!
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: closeLine,
                        column: closeCol,
                        severity: .error,
                        message: "Mismatched `\(s)` — expected closing delimiter for `\(Character(UnicodeScalar(unclosed.char)))` opened at line \(unclosed.line)",
                        source: .staticLint,
                        ruleId: "syntax.mismatched_delimiter",
                        endLine: closeLine,
                        endColumn: closeCol + 1
                    ))
                    stack.removeSubrange(matchIdx..<stack.count)
                } else {
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: filePath,
                        line: closeLine,
                        column: closeCol,
                        severity: .error,
                        message: "Unmatched closing `\(s)`",
                        source: .staticLint,
                        ruleId: "syntax.unmatched_delimiter",
                        endLine: closeLine,
                        endColumn: closeCol + 1
                    ))
                }
                advance(1, emitMasked: true)
                continue
            }

            advance(1, emitMasked: true)
        }

        // Report unclosed opening delimiters (cap at 5 so cascading edits stay readable)
        for unclosed in stack.suffix(5) {
            let ch = Character(UnicodeScalar(unclosed.char))
            diagnostics.append(LCStudioDiagnostic(
                filePath: filePath,
                line: unclosed.line,
                column: unclosed.column,
                severity: .error,
                message: "Unclosed `\(ch)`",
                source: .staticLint,
                ruleId: "syntax.unclosed_delimiter",
                endLine: unclosed.line,
                endColumn: unclosed.column + 1
            ))
        }

        return StructureScanResult(
            maskedCode: String(String.UnicodeScalarView(masked)),
            diagnostics: diagnostics
        )
    }

    // MARK: - Text Position Utilities

    static func extractBalancedBlock(in nsText: NSString, openBraceIndex: Int) -> String? {
        guard openBraceIndex >= 0, openBraceIndex < nsText.length,
              nsText.character(at: openBraceIndex) == 0x7B else { return nil }
        var depth = 0
        var idx = openBraceIndex
        let limit = min(nsText.length, openBraceIndex + 4_000)
        while idx < limit {
            let ch = nsText.character(at: idx)
            if ch == 0x7B { depth += 1 }
            else if ch == 0x7D {
                depth -= 1
                if depth == 0 {
                    return nsText.substring(with: NSRange(location: openBraceIndex, length: idx - openBraceIndex + 1))
                }
            }
            idx += 1
        }
        return nsText.substring(with: NSRange(location: openBraceIndex, length: limit - openBraceIndex))
    }

    static func computeLineStarts(_ nsText: NSString) -> [Int] {
        let length = nsText.length
        var starts: [Int] = [0]
        var idx = 0
        while idx < length {
            if nsText.character(at: idx) == 0x0A {
                starts.append(idx + 1)
            }
            idx += 1
        }
        return starts
    }

    static func lineAndColumn(
        atUTF16Offset offset: Int,
        lineStarts: [Int],
        totalLength: Int
    ) -> (line: Int, col: Int) {
        let clamped = max(0, min(offset, totalLength))
        guard !lineStarts.isEmpty else { return (1, clamped + 1) }
        var lo = 0
        var hi = lineStarts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if lineStarts[mid] <= clamped {
                lo = mid
            } else {
                hi = mid - 1
            }
        }
        return (lo + 1, (clamped - lineStarts[lo]) + 1)
    }

    static func parseLineCol(from text: String) -> (line: Int, col: Int)? {
        guard let regex = lineColErrorRegex else { return nil }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)),
              match.numberOfRanges == 3,
              let line = Int(nsText.substring(with: match.range(at: 1))),
              let col = Int(nsText.substring(with: match.range(at: 2))) else {
            return nil
        }
        return (max(1, line), max(1, col))
    }

    static func parseLineNumber(from text: String) -> Int? {
        guard let regex = lineNumberErrorRegex else { return nil }
        let nsText = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: nsText.length)),
              match.numberOfRanges == 2,
              let line = Int(nsText.substring(with: match.range(at: 1))) else {
            return nil
        }
        return max(1, line)
    }
}
