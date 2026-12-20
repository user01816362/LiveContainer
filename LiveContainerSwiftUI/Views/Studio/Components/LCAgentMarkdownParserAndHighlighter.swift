//
//  LCAgentMarkdownParserAndHighlighter.swift
//  LiveContainerSwiftUI
//
//  Streaming-safe block-level markdown AST, parser, and lightweight code syntax highlighter.
//

import SwiftUI

// MARK: - Streaming-Safe Block-Level Markdown Renderer & Syntax Code Block Card

enum LCAgentMarkdownBlock: Identifiable, Equatable, Sendable {
    case heading(id: Int, level: Int, text: String)
    case paragraph(id: Int, text: String)
    case codeBlock(id: Int, language: String?, code: String, isClosed: Bool)
    case bulletItem(id: Int, indent: Int, text: String)
    case numberedItem(id: Int, number: String, indent: Int, text: String)
    case blockquote(id: Int, text: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case thematicBreak(id: Int)

    var id: Int {
        switch self {
        case .heading(let id, _, _),
             .paragraph(let id, _),
             .codeBlock(let id, _, _, _),
             .bulletItem(let id, _, _),
             .numberedItem(let id, _, _, _),
             .blockquote(let id, _),
             .table(let id, _, _),
             .thematicBreak(let id):
            return id
        }
    }

    nonisolated func withID(_ newID: Int) -> LCAgentMarkdownBlock {
        switch self {
        case .heading(_, let level, let text):
            return .heading(id: newID, level: level, text: text)
        case .paragraph(_, let text):
            return .paragraph(id: newID, text: text)
        case .codeBlock(_, let language, let code, let isClosed):
            return .codeBlock(id: newID, language: language, code: code, isClosed: isClosed)
        case .bulletItem(_, let indent, let text):
            return .bulletItem(id: newID, indent: indent, text: text)
        case .numberedItem(_, let number, let indent, let text):
            return .numberedItem(id: newID, number: number, indent: indent, text: text)
        case .blockquote(_, let text):
            return .blockquote(id: newID, text: text)
        case .table(_, let headers, let rows):
            return .table(id: newID, headers: headers, rows: rows)
        case .thematicBreak:
            return .thematicBreak(id: newID)
        }
    }
}

enum LCAgentMarkdownParser {
    nonisolated static func parse(_ source: String) -> [LCAgentMarkdownBlock] {
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var blocks: [LCAgentMarkdownBlock] = []
        var nextID = 0
        var index = 0

        func makeID() -> Int {
            defer { nextID += 1 }
            return nextID
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                index += 1
                continue
            }

            // 1. Fenced code block (handles unclosed trailing fence safely during streaming)
            if trimmed.hasPrefix("```") {
                let rawInfo = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                let firstToken = rawInfo.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
                let language = firstToken.isEmpty ? nil : firstToken
                index += 1
                var codeLines: [String] = []
                var isClosed = false
                while index < lines.count {
                    let candidate = lines[index]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        isClosed = true
                        index += 1
                        break
                    }
                    codeLines.append(candidate)
                    index += 1
                }
                blocks.append(
                    .codeBlock(
                        id: makeID(),
                        language: language,
                        code: codeLines.joined(separator: "\n"),
                        isClosed: isClosed
                    )
                )
                continue
            }

            // 2. Thematic break (---, ***, ___)
            if isThematicBreak(trimmed) {
                blocks.append(.thematicBreak(id: makeID()))
                index += 1
                continue
            }

            // 3. Heading (# .. ######)
            if let heading = parseHeading(trimmed) {
                blocks.append(.heading(id: makeID(), level: heading.level, text: heading.text))
                index += 1
                continue
            }

            // 4. Blockquote (> ...)
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    var stripped = String(candidate.dropFirst())
                    if stripped.hasPrefix(" ") {
                        stripped = String(stripped.dropFirst())
                    }
                    quoteLines.append(stripped)
                    index += 1
                }
                blocks.append(.blockquote(id: makeID(), text: quoteLines.joined(separator: "\n")))
                continue
            }

            // 5. Bullet list item (-, *, +)
            if let bullet = parseBullet(line) {
                blocks.append(.bulletItem(id: makeID(), indent: bullet.indent, text: bullet.text))
                index += 1
                continue
            }

            // 6. Numbered list item (1. ...)
            if let numbered = parseNumbered(line) {
                blocks.append(.numberedItem(id: makeID(), number: numbered.number, indent: numbered.indent, text: numbered.text))
                index += 1
                continue
            }

            // 7. GFM Pipe Table (header + separator + body rows, streaming-safe)
            if let table = parseTable(startingAt: index, in: lines) {
                blocks.append(.table(id: makeID(), headers: table.headers, rows: table.rows))
                index = table.nextIndex
                continue
            }

            // 8. Paragraph (coalesce contiguous plain lines)
            var paragraphLines: [String] = [line]
            index += 1
            while index < lines.count {
                let nextLine = lines[index]
                let nextTrimmed = nextLine.trimmingCharacters(in: .whitespaces)
                if nextTrimmed.isEmpty
                    || nextTrimmed.hasPrefix("```")
                    || nextTrimmed.hasPrefix(">")
                    || isThematicBreak(nextTrimmed)
                    || parseHeading(nextTrimmed) != nil
                    || parseBullet(nextLine) != nil
                    || parseNumbered(nextLine) != nil
                    || isTableStart(at: index, in: lines) {
                    break
                }
                paragraphLines.append(nextLine)
                index += 1
            }
            blocks.append(.paragraph(id: makeID(), text: paragraphLines.joined(separator: "\n")))
        }

        return blocks
    }

    private nonisolated static func isTableStart(at index: Int, in lines: [String]) -> Bool {
        guard index + 1 < lines.count else { return false }
        let headerLine = lines[index]
        let separatorLine = lines[index + 1]
        guard headerLine.contains("|") else { return false }
        let headers = parseTableCells(headerLine)
        guard !headers.isEmpty else { return false }
        return isTableSeparatorRow(separatorLine, expectedColumnCount: headers.count)
    }

    private nonisolated static func parseTable(
        startingAt startIndex: Int,
        in lines: [String]
    ) -> (headers: [String], rows: [[String]], nextIndex: Int)? {
        guard isTableStart(at: startIndex, in: lines) else { return nil }
        let headers = parseTableCells(lines[startIndex])
        let columnCount = headers.count
        guard columnCount > 0 else { return nil }

        var rows: [[String]] = []
        var cursor = startIndex + 2

        while cursor < lines.count {
            let candidate = lines[cursor]
            let trimmed = candidate.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty
                || trimmed.hasPrefix("```")
                || trimmed.hasPrefix(">")
                || isThematicBreak(trimmed)
                || parseHeading(trimmed) != nil
                || !trimmed.contains("|") {
                break
            }

            var cells = parseTableCells(candidate)
            if cells.count < columnCount {
                cells.append(contentsOf: Array(repeating: "", count: columnCount - cells.count))
            } else if cells.count > columnCount {
                cells = Array(cells.prefix(columnCount))
            }
            rows.append(cells)
            cursor += 1
        }

        return (headers: headers, rows: rows, nextIndex: cursor)
    }

    private nonisolated static func parseTableCells(_ line: String) -> [String] {
        var working = line.trimmingCharacters(in: .whitespaces)
        if working.hasPrefix("|") {
            working.removeFirst()
        }
        // Strip a single unescaped trailing pipe if present
        if working.hasSuffix("|") {
            var backslashCount = 0
            var scan = working.index(before: working.endIndex)
            while scan > working.startIndex {
                scan = working.index(before: scan)
                if working[scan] == "\\" {
                    backslashCount += 1
                } else {
                    break
                }
            }
            if backslashCount.isMultiple(of: 2) {
                working.removeLast()
            }
        }

        var cells: [String] = []
        var current = ""
        var escaped = false

        for ch in working {
            if escaped {
                if ch == "|" {
                    current.append("|")
                } else {
                    current.append("\\")
                    current.append(ch)
                }
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped {
            current.append("\\")
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private nonisolated static func isTableSeparatorRow(_ line: String, expectedColumnCount: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.contains("-") else { return false }
        if expectedColumnCount > 1 && !trimmed.contains("|") {
            return false
        }
        let cells = parseTableCells(trimmed)
        guard !cells.isEmpty else { return false }
        // Match exact column count normally; allow partially streamed trailing separator row
        guard cells.count == expectedColumnCount || (expectedColumnCount > 1 && cells.count < expectedColumnCount && cells.allSatisfy { isSeparatorCell($0, allowShort: true) }) else {
            return false
        }
        let allowShort = expectedColumnCount > 1
        return cells.allSatisfy { isSeparatorCell($0, allowShort: allowShort) }
    }

    private nonisolated static func isSeparatorCell(_ cell: String, allowShort: Bool) -> Bool {
        let trimmed = cell.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return false }
        var body = Substring(trimmed)
        if body.first == ":" {
            body = body.dropFirst()
        }
        if body.last == ":" {
            body = body.dropLast()
        }
        let minDashes = allowShort ? 1 : 3
        return body.count >= minDashes && body.allSatisfy { $0 == "-" }
    }

    private nonisolated static func isThematicBreak(_ trimmed: String) -> Bool {
        let stripped = trimmed.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        return stripped.allSatisfy { $0 == "-" }
            || stripped.allSatisfy { $0 == "*" }
            || stripped.allSatisfy { $0 == "_" }
    }

    private nonisolated static func parseHeading(_ trimmed: String) -> (level: Int, text: String)? {
        var hashes = 0
        for ch in trimmed {
            if ch == "#" {
                hashes += 1
            } else {
                break
            }
        }
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        let title = rest.dropFirst().trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        return (hashes, title)
    }

    private nonisolated static func parseBullet(_ line: String) -> (indent: Int, text: String)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
        let indent = leadingSpaces.reduce(into: 0) { count, ch in
            count += (ch == "\t" ? 2 : 1)
        } / 2
        let remainder = line.dropFirst(leadingSpaces.count)
        guard let marker = remainder.first, marker == "-" || marker == "*" || marker == "+" else {
            return nil
        }
        let afterMarker = remainder.dropFirst()
        guard afterMarker.first == " " else { return nil }
        let body = String(afterMarker.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        return (min(indent, 3), body)
    }

    private nonisolated static func parseNumbered(_ line: String) -> (number: String, indent: Int, text: String)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
        let indent = leadingSpaces.reduce(into: 0) { count, ch in
            count += (ch == "\t" ? 2 : 1)
        } / 2
        let remainder = line.dropFirst(leadingSpaces.count)
        let digits = remainder.prefix(while: { $0.isASCII && $0.isNumber })
        guard !digits.isEmpty, digits.count <= 4 else { return nil }
        let afterDigits = remainder.dropFirst(digits.count)
        guard afterDigits.first == "." || afterDigits.first == ")" else { return nil }
        let afterPunct = afterDigits.dropFirst()
        guard afterPunct.first == " " else { return nil }
        let body = String(afterPunct.dropFirst()).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }
        return (String(digits), min(indent, 3), body)
    }
}

enum LCAgentCodeSyntaxHighlighter {
    private static let keywords: Set<String> = [
        // Swift / ObjC / C
        "actor", "any", "as", "async", "await", "break", "case", "catch", "class",
        "continue", "default", "defer", "do", "else", "enum", "extension", "fallthrough",
        "false", "fileprivate", "final", "for", "func", "guard", "if", "import", "in",
        "init", "inout", "internal", "is", "let", "mutating", "nil", "nonisolated",
        "open", "operator", "override", "private", "protocol", "public", "repeat",
        "rethrows", "return", "self", "Self", "some", "static", "struct", "subscript",
        "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "weak",
        "where", "while", "void", "const", "int", "bool", "char", "uint8_t", "size_t",
        "typedef", "sizeof", "NULL", "YES", "NO", "id", "instancetype",
        // Python / JS / TS / Shell
        "def", "lambda", "from", "with", "yield", "pass", "raise", "None", "True", "False",
        "function", "export", "interface", "type", "new", "typeof", "null", "undefined",
        "fi", "then", "elif", "esac", "done", "local", "echo"
    ]

    nonisolated static func highlight(_ code: String, language: String?) -> AttributedString {
        // Keep scrolling smooth on huge dumps by falling back to plain monospaced text.
        guard code.count <= 24_000 else {
            return AttributedString(code)
        }

        let lowerLang = (language ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hashComments = ["py", "python", "sh", "bash", "zsh", "shell", "yaml", "yml", "toml", "ruby", "rb", "makefile"].contains(lowerLang)
        let jsonMode = ["json", "jsonc", "chart", "charts", "ui", "json-ui", "jsonui"].contains(lowerLang)
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
        var result = AttributedString()
        var inBlockComment = false

        for (lineIndex, rawLine) in lines.enumerated() {
            if lineIndex > 0 {
                result.append(AttributedString("\n"))
            }
            let line = String(rawLine)
            result.append(highlightLine(
                line,
                hashComments: hashComments,
                jsonMode: jsonMode,
                inBlockComment: &inBlockComment
            ))
        }
        return result
    }

    private nonisolated static func highlightLine(
        _ line: String,
        hashComments: Bool,
        jsonMode: Bool,
        inBlockComment: inout Bool
    ) -> AttributedString {
        var output = AttributedString()
        var idx = line.startIndex

        while idx < line.endIndex {
            // Continue an open /* ... */ block comment across lines.
            if inBlockComment {
                if let endRange = line.range(of: "*/", range: idx..<line.endIndex) {
                    var comment = AttributedString(String(line[idx..<endRange.upperBound]))
                    comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                    output.append(comment)
                    idx = endRange.upperBound
                    inBlockComment = false
                    continue
                } else {
                    var comment = AttributedString(String(line[idx...]))
                    comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                    output.append(comment)
                    break
                }
            }

            let ch = line[idx]

            // Line comments (// ...) and block comments (/* ... */)
            if ch == "/" {
                let next = line.index(after: idx)
                if next < line.endIndex && line[next] == "/" {
                    var comment = AttributedString(String(line[idx...]))
                    comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                    output.append(comment)
                    break
                }
                if next < line.endIndex && line[next] == "*" {
                    let searchStart = line.index(after: next)
                    if searchStart < line.endIndex,
                       let endRange = line.range(of: "*/", range: searchStart..<line.endIndex) {
                        var comment = AttributedString(String(line[idx..<endRange.upperBound]))
                        comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                        output.append(comment)
                        idx = endRange.upperBound
                        continue
                    } else {
                        var comment = AttributedString(String(line[idx...]))
                        comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                        output.append(comment)
                        inBlockComment = true
                        break
                    }
                }
            }
            if hashComments && ch == "#" {
                var comment = AttributedString(String(line[idx...]))
                comment[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.secondary
                output.append(comment)
                break
            }

            // Double-quoted & single-quoted strings (plus JSON property key detection)
            if ch == "\"" || ch == "'" {
                let quoteChar = ch
                var cursor = line.index(after: idx)
                var escaped = false
                while cursor < line.endIndex {
                    let cur = line[cursor]
                    cursor = line.index(after: cursor)
                    if escaped {
                        escaped = false
                    } else if cur == "\\" {
                        escaped = true
                    } else if cur == quoteChar {
                        break
                    }
                }

                var isJSONKey = false
                if quoteChar == "\"" && jsonMode {
                    var lookahead = cursor
                    while lookahead < line.endIndex && (line[lookahead] == " " || line[lookahead] == "\t") {
                        lookahead = line.index(after: lookahead)
                    }
                    if lookahead < line.endIndex && line[lookahead] == ":" {
                        isJSONKey = true
                    }
                }

                var literal = AttributedString(String(line[idx..<cursor]))
                literal[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = isJSONKey ? Color.teal : Color.red
                output.append(literal)
                idx = cursor
                continue
            }

            // Attributes / preprocessor directives (@MainActor, @State, #if)
            if ch == "@" || (!hashComments && ch == "#") {
                var cursor = line.index(after: idx)
                while cursor < line.endIndex && (line[cursor].isLetter || line[cursor].isNumber || line[cursor] == "_") {
                    cursor = line.index(after: cursor)
                }
                if cursor > line.index(after: idx) {
                    var token = AttributedString(String(line[idx..<cursor]))
                    token[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.indigo
                    output.append(token)
                    idx = cursor
                    continue
                }
            }

            // Identifiers & keywords
            if ch.isLetter || ch == "_" {
                var cursor = line.index(after: idx)
                while cursor < line.endIndex && (line[cursor].isLetter || line[cursor].isNumber || line[cursor] == "_") {
                    cursor = line.index(after: cursor)
                }
                let word = String(line[idx..<cursor])
                var token = AttributedString(word)
                if keywords.contains(word) {
                    token[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.purple
                } else if let first = word.first, first.isUppercase, word.count > 1 {
                    token[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.teal
                }
                output.append(token)
                idx = cursor
                continue
            }

            // Numeric literals
            if ch.isASCII && ch.isNumber {
                var cursor = line.index(after: idx)
                while cursor < line.endIndex {
                    let c = line[cursor]
                    if c.isNumber || c == "." || c == "_" || c == "x" || c == "X" || ("a"..."f").contains(c) || ("A"..."F").contains(c) {
                        cursor = line.index(after: cursor)
                    } else {
                        break
                    }
                }
                var number = AttributedString(String(line[idx..<cursor]))
                number[AttributeScopes.SwiftUIAttributes.ForegroundColorAttribute.self] = Color.blue
                output.append(number)
                idx = cursor
                continue
            }

            // Plain punctuation / whitespace run
            var cursor = line.index(after: idx)
            while cursor < line.endIndex {
                let c = line[cursor]
                if c == "/" || c == "\"" || c == "'" || c == "@" || c == "#" || c.isLetter || c == "_" || (c.isASCII && c.isNumber) {
                    break
                }
                cursor = line.index(after: cursor)
            }
            output.append(AttributedString(String(line[idx..<cursor])))
            idx = cursor
        }

        return output
    }
}
