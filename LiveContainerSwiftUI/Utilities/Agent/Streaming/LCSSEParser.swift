//
//  LCSSEParser.swift
//  LiveContainerSwiftUI
//
//  Incremental UTF-8 Server-Sent Events parser and partial tool-input live write preview scanner.
//

import Foundation

// MARK: - Incremental Server-Sent Events Parser

struct LCSSEParser: Sendable {
    private var byteBuffer: [UInt8] = []
    private var bomCandidate: [UInt8] = []
    private var checkedBOM = false
    private var pendingCarriageReturn = false
    private var currentEvent: String?
    private var dataLines: [String] = []

    init() {}

    mutating func feed(_ data: Data) -> [(event: String?, data: String)] {
        guard !data.isEmpty else { return [] }
        var emitted: [(event: String?, data: String)] = []

        for byte in data {
            if !checkedBOM {
                if handleBOMByte(byte, emitted: &emitted) {
                    continue
                }
            }
            processByte(byte, emitted: &emitted)
        }

        return emitted
    }

    mutating func feed(_ text: String) -> [(event: String?, data: String)] {
        feed(Data(text.utf8))
    }

    mutating func finish() -> [(event: String?, data: String)] {
        var emitted: [(event: String?, data: String)] = []

        if !checkedBOM && !bomCandidate.isEmpty {
            checkedBOM = true
            let pending = bomCandidate
            bomCandidate.removeAll(keepingCapacity: false)
            for byte in pending {
                processByte(byte, emitted: &emitted)
            }
        }

        pendingCarriageReturn = false

        if !byteBuffer.isEmpty {
            let line = String(decoding: byteBuffer, as: UTF8.self)
            byteBuffer.removeAll(keepingCapacity: false)
            processLine(line, emitted: &emitted)
        }

        if !dataLines.isEmpty {
            emitted.append((event: currentEvent, data: dataLines.joined(separator: "\n")))
            currentEvent = nil
            dataLines.removeAll(keepingCapacity: false)
        } else {
            currentEvent = nil
        }

        return emitted
    }

    // MARK: Private Helpers

    /// Returns `true` if `byte` was consumed by BOM detection.
    private mutating func handleBOMByte(_ byte: UInt8, emitted: inout [(event: String?, data: String)]) -> Bool {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let expected = bom[bomCandidate.count]
        if byte == expected {
            bomCandidate.append(byte)
            if bomCandidate.count == bom.count {
                bomCandidate.removeAll(keepingCapacity: false)
                checkedBOM = true
            }
            return true
        }

        checkedBOM = true
        if !bomCandidate.isEmpty {
            let buffered = bomCandidate
            bomCandidate.removeAll(keepingCapacity: false)
            for prevByte in buffered {
                processByte(prevByte, emitted: &emitted)
            }
        }
        return false
    }

    private mutating func processByte(_ byte: UInt8, emitted: inout [(event: String?, data: String)]) {
        if pendingCarriageReturn {
            pendingCarriageReturn = false
            if byte == 0x0A { // Paired LF of CRLF
                return
            }
        }

        if byte == 0x0D { // CR
            let line = String(decoding: byteBuffer, as: UTF8.self)
            byteBuffer.removeAll(keepingCapacity: true)
            processLine(line, emitted: &emitted)
            pendingCarriageReturn = true
        } else if byte == 0x0A { // LF
            let line = String(decoding: byteBuffer, as: UTF8.self)
            byteBuffer.removeAll(keepingCapacity: true)
            processLine(line, emitted: &emitted)
        } else {
            byteBuffer.append(byte)
        }
    }

    private mutating func processLine(_ line: String, emitted: inout [(event: String?, data: String)]) {
        // Empty line dispatches the accumulated event.
        if line.isEmpty {
            if !dataLines.isEmpty {
                emitted.append((event: currentEvent, data: dataLines.joined(separator: "\n")))
                dataLines.removeAll(keepingCapacity: true)
            }
            currentEvent = nil
            return
        }

        // Comment line per SSE specification.
        if line.first == ":" {
            return
        }

        let field: String
        let value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            let afterColon = line.index(after: colonIndex)
            if afterColon < line.endIndex, line[afterColon] == " " {
                value = String(line[line.index(after: afterColon)...])
            } else {
                value = String(line[afterColon...])
            }
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            currentEvent = value.isEmpty ? nil : value
        case "data":
            dataLines.append(value)
        default:
            break
        }
    }
}

// MARK: - Partial Tool Input Live Write Preview Scanner

struct LCPartialToolInputScanner: Sendable {
    private(set) var toolName: String
    private(set) var accumulatedJSON: String = ""
    let maxTailLines: Int

    init(toolName: String = "", maxTailLines: Int = 8) {
        self.toolName = toolName
        self.maxTailLines = max(1, maxTailLines)
    }

    mutating func reset(toolName: String = "") {
        self.toolName = toolName
        self.accumulatedJSON = ""
    }

    mutating func append(_ partialJSON: String) -> LCAgentLiveWritePreview? {
        accumulatedJSON.append(partialJSON)
        return Self.scan(toolName: toolName, partialJSON: accumulatedJSON, maxTailLines: maxTailLines)
    }

    var currentPreview: LCAgentLiveWritePreview? {
        Self.scan(toolName: toolName, partialJSON: accumulatedJSON, maxTailLines: maxTailLines)
    }

    static func scan(
        toolName: String,
        partialJSON: String,
        maxTailLines: Int = 8
    ) -> LCAgentLiveWritePreview? {
        guard isWriteTool(toolName), !partialJSON.isEmpty else {
            return nil
        }

        let fields = extractPartialTopLevelStrings(from: partialJSON)
        let filePath = fields["path"]
            ?? fields["file_path"]
            ?? fields["relative_path"]
            ?? ""
        let content = fields["content"]
            ?? fields["new_text"]
            ?? fields["new_string"]
            ?? fields["replacement"]

        if filePath.isEmpty && (content == nil || content?.isEmpty == true) {
            return nil
        }

        let body = content ?? ""
        let byteCount = body.utf8.count
        let (lineCount, tailLines) = summarizeLines(body, maxTailLines: max(1, maxTailLines))

        return LCAgentLiveWritePreview(
            toolName: toolName,
            filePath: filePath,
            lineCount: lineCount,
            byteCount: byteCount,
            tailLines: tailLines
        )
    }

    // MARK: Private JSON Partial Scanner

    private static func isWriteTool(_ name: String) -> Bool {
        let lower = name.lowercased()
        switch lower {
        case "write_file", "edit_file", "create_file", "patch_file", "replace_in_file",
             "studio_write_file", "studio_edit_file":
            return true
        default:
            return lower.contains("write_file") || lower.contains("edit_file")
        }
    }

    private static func summarizeLines(_ text: String, maxTailLines: Int) -> (lineCount: Int, tailLines: String) {
        guard !text.isEmpty else {
            return (0, "")
        }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count > 1 && lines.last == "" {
            lines.removeLast()
        }
        let count = lines.count
        let tail = lines.suffix(maxTailLines).joined(separator: "\n")
        return (count, tail)
    }

    /// Resiliently scans top-level `"key": "string"` pairs from a complete or truncated JSON object.
    private static func extractPartialTopLevelStrings(from json: String) -> [String: String] {
        var result: [String: String] = [:]
        let scalars = json.unicodeScalars
        var index = scalars.startIndex
        let end = scalars.endIndex

        func skipWhitespace() {
            while index < end {
                let s = scalars[index]
                if s == " " || s == "\t" || s == "\n" || s == "\r" {
                    index = scalars.index(after: index)
                } else {
                    break
                }
            }
        }

        func readHex4(from start: String.UnicodeScalarView.Index) -> (UInt32, String.UnicodeScalarView.Index)? {
            var cursor = start
            var value: UInt32 = 0
            for _ in 0..<4 {
                guard cursor < end else { return nil }
                let digit = scalars[cursor].value
                let nibble: UInt32
                switch digit {
                case 48...57: nibble = digit - 48
                case 65...70: nibble = digit - 55
                case 97...102: nibble = digit - 87
                default: return nil
                }
                value = (value << 4) | nibble
                cursor = scalars.index(after: cursor)
            }
            return (value, cursor)
        }

        /// Parses a JSON string starting at the opening `"`.
        /// Returns `(decodedValue, wasClosed)`.
        func parseJSONString() -> (String, Bool)? {
            guard index < end, scalars[index] == "\"" else { return nil }
            index = scalars.index(after: index)

            var decoded = ""
            decoded.reserveCapacity(64)

            while index < end {
                let scalar = scalars[index]
                index = scalars.index(after: index)

                if scalar == "\"" {
                    return (decoded, true)
                }
                if scalar == "\\" {
                    guard index < end else {
                        // Truncated right after backslash
                        return (decoded, false)
                    }
                    let escaped = scalars[index]
                    index = scalars.index(after: index)
                    switch escaped {
                    case "\"": decoded.append("\"")
                    case "\\": decoded.append("\\")
                    case "/": decoded.append("/")
                    case "b": decoded.append("\u{0008}")
                    case "f": decoded.append("\u{000C}")
                    case "n": decoded.append("\n")
                    case "r": decoded.append("\r")
                    case "t": decoded.append("\t")
                    case "u":
                        guard let (codeUnit, afterHex) = readHex4(from: index) else {
                            // Incomplete \uXXXX at end of partial chunk
                            return (decoded, false)
                        }
                        index = afterHex
                        if (0xD800...0xDBFF).contains(codeUnit) {
                            // High surrogate; check for trailing \uXXXX low surrogate
                            let saved = index
                            if index < end, scalars[index] == "\\" {
                                let afterSlash = scalars.index(after: index)
                                if afterSlash < end, scalars[afterSlash] == "u" {
                                    let lowStart = scalars.index(after: afterSlash)
                                    if let (lowUnit, afterLow) = readHex4(from: lowStart),
                                       (0xDC00...0xDFFF).contains(lowUnit) {
                                        index = afterLow
                                        let combined = 0x10000 + ((codeUnit - 0xD800) << 10) + (lowUnit - 0xDC00)
                                        if let unicodeScalar = UnicodeScalar(combined) {
                                            decoded.unicodeScalars.append(unicodeScalar)
                                        }
                                        continue
                                    } else if lowStart == end || scalars.distance(from: lowStart, to: end) < 4 {
                                        // Incomplete low surrogate at end of partial chunk
                                        index = saved
                                        return (decoded, false)
                                    }
                                } else if afterSlash == end {
                                    index = saved
                                    return (decoded, false)
                                }
                            } else if index == end {
                                return (decoded, false)
                            }
                            decoded.append("\u{FFFD}")
                        } else if let unicodeScalar = UnicodeScalar(codeUnit) {
                            decoded.unicodeScalars.append(unicodeScalar)
                        }
                    default:
                        decoded.unicodeScalars.append(escaped)
                    }
                } else {
                    decoded.unicodeScalars.append(scalar)
                }
            }

            return (decoded, false)
        }

        func skipNonStringValue() -> Bool {
            guard index < end else { return false }
            let startScalar = scalars[index]
            if startScalar == "{" || startScalar == "[" {
                var depth = 0
                var inString = false
                var escaped = false
                while index < end {
                    let s = scalars[index]
                    index = scalars.index(after: index)
                    if inString {
                        if escaped {
                            escaped = false
                        } else if s == "\\" {
                            escaped = true
                        } else if s == "\"" {
                            inString = false
                        }
                    } else {
                        if s == "\"" {
                            inString = true
                        } else if s == "{" || s == "[" {
                            depth += 1
                        } else if s == "}" || s == "]" {
                            depth -= 1
                            if depth == 0 {
                                return true
                            }
                        }
                    }
                }
                return false
            }

            // Primitive: number, boolean, null
            while index < end {
                let s = scalars[index]
                if s == "," || s == "}" || s == " " || s == "\t" || s == "\n" || s == "\r" {
                    return true
                }
                index = scalars.index(after: index)
            }
            return false
        }

        skipWhitespace()
        guard index < end, scalars[index] == "{" else {
            return result
        }
        index = scalars.index(after: index)

        while index < end {
            skipWhitespace()
            guard index < end else { break }
            if scalars[index] == "}" {
                break
            }
            if scalars[index] == "," {
                index = scalars.index(after: index)
                continue
            }

            guard let (key, keyClosed) = parseJSONString(), keyClosed else {
                break
            }

            skipWhitespace()
            guard index < end, scalars[index] == ":" else {
                break
            }
            index = scalars.index(after: index)
            skipWhitespace()
            guard index < end else {
                break
            }

            if scalars[index] == "\"" {
                if let (value, valueClosed) = parseJSONString() {
                    result[key] = value
                    if !valueClosed {
                        break
                    }
                } else {
                    break
                }
            } else {
                if !skipNonStringValue() {
                    break
                }
            }
        }

        return result
    }
}
