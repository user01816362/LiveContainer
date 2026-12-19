//
//  LCStudioBuildModels.swift
//  LiveContainerSwiftUI
//
//  Sendable build result models, launch modes, and compiler/linker diagnostic
//  parsing for LiveContainer Studio IDE.
//

import Foundation

// MARK: - Diagnostics

enum LCStudioDiagnosticSeverity: String, CaseIterable, Codable, Hashable, Sendable {
    case error
    case warning
    case note

    var displayName: String {
        switch self {
        case .error: return "Error"
        case .warning: return "Warning"
        case .note: return "Note"
        }
    }

    var systemImage: String {
        switch self {
        case .error: return "xmark.octagon.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .note: return "info.circle.fill"
        }
    }
}

enum LCStudioDiagnosticSource: String, Codable, Hashable, Sendable {
    case build
    case liveTypecheck
    case staticLint
    case linuxLinter
}

struct LCStudioDiagnostic: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let filePath: String?
    let line: Int?
    let column: Int?
    let severity: LCStudioDiagnosticSeverity
    let message: String
    let source: LCStudioDiagnosticSource?
    let ruleId: String?
    let endLine: Int?
    let endColumn: Int?
    let quickFixTitle: String?
    let quickFixReplacement: String?

    init(
        id: UUID = UUID(),
        filePath: String? = nil,
        line: Int? = nil,
        column: Int? = nil,
        severity: LCStudioDiagnosticSeverity,
        message: String,
        source: LCStudioDiagnosticSource? = nil,
        ruleId: String? = nil,
        endLine: Int? = nil,
        endColumn: Int? = nil,
        quickFixTitle: String? = nil,
        quickFixReplacement: String? = nil
    ) {
        self.id = id
        self.filePath = filePath
        self.line = line
        self.column = column
        self.severity = severity
        self.message = message
        self.source = source
        self.ruleId = ruleId
        self.endLine = endLine
        self.endColumn = endColumn
        self.quickFixTitle = quickFixTitle
        self.quickFixReplacement = quickFixReplacement
    }

    enum CodingKeys: String, CodingKey {
        case id
        case filePath
        case line
        case column
        case severity
        case message
        case source
        case ruleId
        case endLine
        case endColumn
        case quickFixTitle
        case quickFixReplacement
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? container.decode(UUID.self, forKey: .id)) ?? UUID()
        self.filePath = try container.decodeIfPresent(String.self, forKey: .filePath)
        self.line = try container.decodeIfPresent(Int.self, forKey: .line)
        self.column = try container.decodeIfPresent(Int.self, forKey: .column)
        self.severity = (try? container.decode(LCStudioDiagnosticSeverity.self, forKey: .severity)) ?? .error
        self.message = (try? container.decode(String.self, forKey: .message)) ?? ""
        self.source = try container.decodeIfPresent(LCStudioDiagnosticSource.self, forKey: .source)
        self.ruleId = try container.decodeIfPresent(String.self, forKey: .ruleId)
        self.endLine = try container.decodeIfPresent(Int.self, forKey: .endLine)
        self.endColumn = try container.decodeIfPresent(Int.self, forKey: .endColumn)
        self.quickFixTitle = try container.decodeIfPresent(String.self, forKey: .quickFixTitle)
        self.quickFixReplacement = try container.decodeIfPresent(String.self, forKey: .quickFixReplacement)
    }

    var locationText: String? {
        guard let filePath, !filePath.isEmpty else { return nil }
        if let line, let column {
            return "\(filePath):\(line):\(column)"
        }
        if let line {
            return "\(filePath):\(line)"
        }
        return filePath
    }
}

// MARK: - Launch Mode

enum LCStudioLaunchMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case buildOnly
    case installOnly = "install_only"
    case installAndStage = "install_and_stage"
    case installAndMultitask
    case installAndDebugStudio
    case runInLinux = "run_in_linux"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .buildOnly:
            return "Build Only"
        case .installOnly:
            return "Build & Install"
        case .installAndStage:
            return "Build & Run in Stage"
        case .installAndMultitask:
            return "Build & Run"
        case .installAndDebugStudio:
            return "Build & Debug"
        case .runInLinux:
            return "Run in Linux"
        }
    }

    var systemImage: String {
        switch self {
        case .buildOnly:
            return "hammer"
        case .installOnly:
            return "square.and.arrow.down.fill"
        case .installAndStage:
            return "rectangle.inset.filled"
        case .installAndMultitask:
            return "play.fill"
        case .installAndDebugStudio:
            return "ladybug.fill"
        case .runInLinux:
            return "terminal.fill"
        }
    }
}

// MARK: - Export Artifact & Phase Timing

enum LCStudioExportArtifact: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case ipa = "ipa"
    case dylib = "dylib"
    case framework = "framework"
    case deb = "deb"
    case debRootful = "deb_rootful"
    case projectZip = "project_zip"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ipa: return "Standalone IPA (.ipa)"
        case .dylib: return "Module Binary (.dylib)"
        case .framework: return "Dynamic Framework (.framework.zip)"
        case .deb: return "Rootless Debian Package (.deb)"
        case .debRootful: return "Rootful Debian Package (.deb)"
        case .projectZip: return "Studio Project Archive (.zip)"
        }
    }
}

struct LCStudioPhaseTiming: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String
    let durationSeconds: Double

    init(id: String = UUID().uuidString, name: String, durationSeconds: Double) {
        self.id = id
        self.name = name
        self.durationSeconds = durationSeconds
    }
}

// MARK: - Build Result

struct LCStudioBuildResult: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let projectId: String
    let succeeded: Bool
    let durationSeconds: Double
    let backendUsed: String
    let sdkVersion: String
    let minimumIOSVersion: String
    let diagnostics: [LCStudioDiagnostic]
    let rawLog: String
    let outputAppPath: String?
    let outputDylibPath: String?
    let outputIPAPath: String?
    let installedBundleId: String?
    let timestamp: Date
    var phaseTimings: [LCStudioPhaseTiming] = []
    var memoryBeforeBytes: UInt64 = 0
    var memoryAfterBytes: UInt64 = 0
    var cachedObjectCount: Int = 0
    var compiledFileCount: Int = 0
    var outputFrameworkPath: String? = nil

    init(
        id: UUID = UUID(),
        projectId: String,
        succeeded: Bool,
        durationSeconds: Double,
        backendUsed: String,
        sdkVersion: String,
        minimumIOSVersion: String,
        diagnostics: [LCStudioDiagnostic],
        rawLog: String,
        outputAppPath: String? = nil,
        outputDylibPath: String? = nil,
        outputIPAPath: String? = nil,
        installedBundleId: String? = nil,
        timestamp: Date = Date(),
        phaseTimings: [LCStudioPhaseTiming] = [],
        memoryBeforeBytes: UInt64 = 0,
        memoryAfterBytes: UInt64 = 0,
        cachedObjectCount: Int = 0,
        compiledFileCount: Int = 0,
        outputFrameworkPath: String? = nil
    ) {
        self.id = id
        self.projectId = projectId
        self.succeeded = succeeded
        self.durationSeconds = durationSeconds
        self.backendUsed = backendUsed
        self.sdkVersion = sdkVersion
        self.minimumIOSVersion = minimumIOSVersion
        self.diagnostics = diagnostics
        self.rawLog = rawLog
        self.outputAppPath = outputAppPath
        self.outputDylibPath = outputDylibPath
        self.outputIPAPath = outputIPAPath
        self.installedBundleId = installedBundleId
        self.timestamp = timestamp
        self.phaseTimings = phaseTimings
        self.memoryBeforeBytes = memoryBeforeBytes
        self.memoryAfterBytes = memoryAfterBytes
        self.cachedObjectCount = cachedObjectCount
        self.compiledFileCount = compiledFileCount
        self.outputFrameworkPath = outputFrameworkPath
    }

    enum CodingKeys: String, CodingKey {
        case id, projectId, succeeded, durationSeconds, backendUsed, sdkVersion, minimumIOSVersion
        case diagnostics, rawLog, outputAppPath, outputDylibPath, outputIPAPath, installedBundleId, timestamp
        case phaseTimings, memoryBeforeBytes, memoryAfterBytes, cachedObjectCount, compiledFileCount, outputFrameworkPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.projectId = try c.decode(String.self, forKey: .projectId)
        self.succeeded = try c.decode(Bool.self, forKey: .succeeded)
        self.durationSeconds = try c.decode(Double.self, forKey: .durationSeconds)
        self.backendUsed = try c.decode(String.self, forKey: .backendUsed)
        self.sdkVersion = try c.decode(String.self, forKey: .sdkVersion)
        self.minimumIOSVersion = try c.decode(String.self, forKey: .minimumIOSVersion)
        self.diagnostics = try c.decodeIfPresent([LCStudioDiagnostic].self, forKey: .diagnostics) ?? []
        self.rawLog = try c.decodeIfPresent(String.self, forKey: .rawLog) ?? ""
        self.outputAppPath = try c.decodeIfPresent(String.self, forKey: .outputAppPath)
        self.outputDylibPath = try c.decodeIfPresent(String.self, forKey: .outputDylibPath)
        self.outputIPAPath = try c.decodeIfPresent(String.self, forKey: .outputIPAPath)
        self.installedBundleId = try c.decodeIfPresent(String.self, forKey: .installedBundleId)
        self.timestamp = try c.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        self.phaseTimings = try c.decodeIfPresent([LCStudioPhaseTiming].self, forKey: .phaseTimings) ?? []
        self.memoryBeforeBytes = try c.decodeIfPresent(UInt64.self, forKey: .memoryBeforeBytes) ?? 0
        self.memoryAfterBytes = try c.decodeIfPresent(UInt64.self, forKey: .memoryAfterBytes) ?? 0
        self.cachedObjectCount = try c.decodeIfPresent(Int.self, forKey: .cachedObjectCount) ?? 0
        self.compiledFileCount = try c.decodeIfPresent(Int.self, forKey: .compiledFileCount) ?? 0
        self.outputFrameworkPath = try c.decodeIfPresent(String.self, forKey: .outputFrameworkPath)
    }

    var errorCount: Int {
        diagnostics.reduce(into: 0) { count, diag in
            if diag.severity == .error { count += 1 }
        }
    }

    var warningCount: Int {
        diagnostics.reduce(into: 0) { count, diag in
            if diag.severity == .warning { count += 1 }
        }
    }

    var summaryText: String {
        let formattedDuration = String(format: "%.1fs", max(0, durationSeconds))
        if succeeded {
            var parts: [String] = ["Build succeeded in \(formattedDuration)"]
            if warningCount > 0 {
                parts.append("\(warningCount) warning\(warningCount == 1 ? "" : "s")")
            }
            if let installedBundleId, !installedBundleId.isEmpty {
                parts.append("Installed \(installedBundleId)")
            }
            return parts.joined(separator: " • ")
        } else {
            var counts: [String] = []
            if errorCount > 0 {
                counts.append("\(errorCount) error\(errorCount == 1 ? "" : "s")")
            }
            if warningCount > 0 {
                counts.append("\(warningCount) warning\(warningCount == 1 ? "" : "s")")
            }
            if counts.isEmpty {
                return "Build failed in \(formattedDuration)"
            }
            return "Build failed (\(counts.joined(separator: ", "))) in \(formattedDuration)"
        }
    }
}

// MARK: - Diagnostics Parser

enum LCDiagnosticsParser {
    private struct DedupeKey: Hashable {
        let filePath: String?
        let line: Int?
        let column: Int?
        let severity: LCStudioDiagnosticSeverity
        let message: String
    }

    /// Parses Swift, Clang, `ld64`, `ld64.lld`, `xcodebuild`, `tsc`, `eslint` compact,
    /// `ruff`/`pyflakes`, and `shellcheck -f gcc` output logs into deduplicated,
    /// project-relative diagnostics.
    static func parse(_ log: String, projectRootPath: String? = nil) -> [LCStudioDiagnostic] {
        guard !log.isEmpty else { return [] }

        let rootPrefixes = buildNormalizedRootPrefixes(from: projectRootPath)
        let lines = stripANSIEscapes(log)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var results: [LCStudioDiagnostic] = []
        var seen = Set<DedupeKey>()

        func appendUnique(
            filePath: String?,
            line: Int?,
            column: Int?,
            severity: LCStudioDiagnosticSeverity,
            message: String,
            source: LCStudioDiagnosticSource? = nil,
            ruleId: String? = nil
        ) {
            let trimmedMessage = message.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedMessage.isEmpty else { return }

            let normalizedPath = filePath.flatMap { normalizePath($0, rootPrefixes: rootPrefixes) }
            let normalizedLine = (line ?? 0) > 0 ? line : nil
            let normalizedColumn = (column ?? 0) > 0 ? column : nil

            let key = DedupeKey(
                filePath: normalizedPath,
                line: normalizedLine,
                column: normalizedColumn,
                severity: severity,
                message: trimmedMessage
            )
            guard seen.insert(key).inserted else { return }

            results.append(LCStudioDiagnostic(
                filePath: normalizedPath,
                line: normalizedLine,
                column: normalizedColumn,
                severity: severity,
                message: trimmedMessage,
                source: source,
                ruleId: ruleId
            ))
        }

        var index = 0
        while index < lines.count {
            let rawLine = lines[index]
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            index += 1

            guard !trimmed.isEmpty else { continue }

            // 1. Linker "Undefined symbols ..." block (may span indented continuation lines)
            if trimmed.hasPrefix("Undefined symbols") {
                var symbolDetails: [String] = []
                while index < lines.count {
                    let nextRaw = lines[index]
                    let isIndented = nextRaw.hasPrefix(" ") || nextRaw.hasPrefix("\t")
                    let nextTrimmed = nextRaw.trimmingCharacters(in: .whitespaces)
                    if !isIndented || nextTrimmed.isEmpty {
                        break
                    }
                    if nextTrimmed.hasPrefix("\"") {
                        let symbolName: String
                        if let closingQuote = nextTrimmed.dropFirst().firstIndex(of: "\"") {
                            symbolName = String(nextTrimmed[nextTrimmed.index(after: nextTrimmed.startIndex)..<closingQuote])
                        } else {
                            symbolName = nextTrimmed
                        }
                        if !symbolName.isEmpty && symbolDetails.count < 8 {
                            symbolDetails.append(symbolName)
                        }
                    }
                    index += 1
                }

                let combinedMessage: String
                if symbolDetails.isEmpty {
                    combinedMessage = trimmed
                } else {
                    let header = trimmed.hasSuffix(":") ? String(trimmed.dropLast()) : trimmed
                    combinedMessage = "\(header): \(symbolDetails.joined(separator: ", "))"
                }
                appendUnique(
                    filePath: nil,
                    line: nil,
                    column: nil,
                    severity: .error,
                    message: combinedMessage
                )
                continue
            }

            // 2. Linker diagnostics: `ld: ...`, `ld64.lld: ...`, `lld: ...`
            if let linkerDiag = parseLinkerLine(trimmed) {
                appendUnique(
                    filePath: nil,
                    line: nil,
                    column: nil,
                    severity: linkerDiag.severity,
                    message: linkerDiag.message
                )
                continue
            }

            // 3. TypeScript compiler (`tsc`): `file.ts(line,col): error TS1234: msg`
            if let tscDiag = parseTypeScriptLine(trimmed) {
                appendUnique(
                    filePath: tscDiag.filePath,
                    line: tscDiag.line,
                    column: tscDiag.column,
                    severity: tscDiag.severity,
                    message: tscDiag.message,
                    source: tscDiag.source,
                    ruleId: tscDiag.ruleId
                )
                continue
            }

            // 4. ESLint compact format: `file.js: line N, col M, Error - msg (rule)`
            if let eslintDiag = parseESLintCompactLine(trimmed) {
                appendUnique(
                    filePath: eslintDiag.filePath,
                    line: eslintDiag.line,
                    column: eslintDiag.column,
                    severity: eslintDiag.severity,
                    message: eslintDiag.message,
                    source: eslintDiag.source,
                    ruleId: eslintDiag.ruleId
                )
                continue
            }

            // 5. Swift / Clang / shellcheck -f gcc diagnostics:
            //    `<path>:<line>:<col>: error|warning|note: <msg>` (plus optional `[SC2086]`)
            if let compilerDiag = parseCompilerDiagnosticLine(trimmed) {
                appendUnique(
                    filePath: compilerDiag.filePath,
                    line: compilerDiag.line,
                    column: compilerDiag.column,
                    severity: compilerDiag.severity,
                    message: compilerDiag.message,
                    source: compilerDiag.source,
                    ruleId: compilerDiag.ruleId
                )
                continue
            }

            // 6. Ruff / Pyflakes diagnostics: `file.py:line:col: E123 msg`
            if let pyDiag = parseRuffOrPyflakesLine(trimmed) {
                appendUnique(
                    filePath: pyDiag.filePath,
                    line: pyDiag.line,
                    column: pyDiag.column,
                    severity: pyDiag.severity,
                    message: pyDiag.message,
                    source: pyDiag.source,
                    ruleId: pyDiag.ruleId
                )
                continue
            }

            // 7. Bare diagnostics without path: `error: ...`, `fatal error: ...`, `warning: ...`, `note: ...`
            if let bareDiag = parseBareDiagnosticLine(trimmed) {
                appendUnique(
                    filePath: nil,
                    line: nil,
                    column: nil,
                    severity: bareDiag.severity,
                    message: bareDiag.message
                )
                continue
            }
        }

        return results
    }

    // MARK: - Line Parsers

    private struct ParsedLine {
        let filePath: String?
        let line: Int?
        let column: Int?
        let severity: LCStudioDiagnosticSeverity
        let message: String
        let source: LCStudioDiagnosticSource?
        let ruleId: String?

        init(
            filePath: String?,
            line: Int?,
            column: Int?,
            severity: LCStudioDiagnosticSeverity,
            message: String,
            source: LCStudioDiagnosticSource? = nil,
            ruleId: String? = nil
        ) {
            self.filePath = filePath
            self.line = line
            self.column = column
            self.severity = severity
            self.message = message
            self.source = source
            self.ruleId = ruleId
        }
    }

    private static let severityMarkers: [(token: String, severity: LCStudioDiagnosticSeverity)] = [
        (": fatal error: ", .error),
        (": error: ", .error),
        (": warning: ", .warning),
        (": note: ", .note),
    ]

    private static func parseCompilerDiagnosticLine(_ line: String) -> ParsedLine? {
        // Find the earliest matching severity marker so messages containing ": note: " or ": error: "
        // later in the text don't split the real message.
        var bestMatch: (range: Range<String.Index>, severity: LCStudioDiagnosticSeverity)? = nil
        for marker in severityMarkers {
            if let range = line.range(of: marker.token) {
                if bestMatch == nil || range.lowerBound < bestMatch!.range.lowerBound {
                    bestMatch = (range, marker.severity)
                }
            }
        }
        guard let match = bestMatch else { return nil }

        let prefix = String(line[..<match.range.lowerBound]).trimmingCharacters(in: .whitespaces)
        let message = String(line[match.range.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !message.isEmpty else { return nil }

        // Tool-prefixed errors without a file location (e.g. `swift-frontend: error: ...`, `clang: warning: ...`)
        let lowerPrefix = prefix.lowercased()
        let toolPrefixes = ["swift-frontend", "swiftc", "swift", "clang", "clang++", "xcodebuild", "codesign", "otc_frontend", "otc_link"]
        if toolPrefixes.contains(lowerPrefix) || toolPrefixes.contains(where: { lowerPrefix.hasSuffix("/\($0)") }) {
            return ParsedLine(
                filePath: nil,
                line: nil,
                column: nil,
                severity: match.severity,
                message: message
            )
        }

        let (filePath, lineNumber, columnNumber) = splitLocationPrefix(prefix)

        // Detect shellcheck `-f gcc` suffix `[SC2086]`
        if let scParsed = extractShellCheckRule(from: message) {
            return ParsedLine(
                filePath: filePath,
                line: lineNumber,
                column: columnNumber,
                severity: match.severity,
                message: scParsed.message,
                source: .linuxLinter,
                ruleId: scParsed.ruleId
            )
        }

        return ParsedLine(
            filePath: filePath,
            line: lineNumber,
            column: columnNumber,
            severity: match.severity,
            message: message
        )
    }

    /// Extracts trailing `[SCxxxx]` rule tag from `shellcheck -f gcc` diagnostics.
    private static func extractShellCheckRule(from message: String) -> (message: String, ruleId: String)? {
        guard message.hasSuffix("]"), let openBracket = message.lastIndex(of: "[") else {
            return nil
        }
        let code = String(message[message.index(after: openBracket)..<message.index(before: message.endIndex)])
        guard code.hasPrefix("SC"), code.count >= 4, code.dropFirst(2).allSatisfy(\.isNumber) else {
            return nil
        }
        let cleaned = String(message[..<openBracket]).trimmingCharacters(in: .whitespaces)
        return (cleaned.isEmpty ? message : cleaned, code)
    }

    /// Parses TypeScript (`tsc`) diagnostics:
    /// `file.ts(line,col): error TS1234: msg` or `file.ts(line,col): warning TS1234: msg`
    private static func parseTypeScriptLine(_ line: String) -> ParsedLine? {
        guard let markerRange = line.range(of: "): ") else { return nil }
        let locPrefix = String(line[..<markerRange.lowerBound])
        guard let openParen = locPrefix.lastIndex(of: "(") else { return nil }
        let filePath = String(locPrefix[..<openParen]).trimmingCharacters(in: .whitespaces)
        let coords = String(locPrefix[locPrefix.index(after: openParen)...])
        let coordParts = coords.split(separator: ",")
        guard !filePath.isEmpty,
              coordParts.count == 2,
              let lineNum = Int(coordParts[0].trimmingCharacters(in: .whitespaces)),
              let colNum = Int(coordParts[1].trimmingCharacters(in: .whitespaces)) else {
            return nil
        }

        let tail = String(line[markerRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        let severity: LCStudioDiagnosticSeverity
        let afterSeverity: String
        if tail.hasPrefix("error ") {
            severity = .error
            afterSeverity = String(tail.dropFirst("error ".count))
        } else if tail.hasPrefix("warning ") {
            severity = .warning
            afterSeverity = String(tail.dropFirst("warning ".count))
        } else if tail.hasPrefix("message ") {
            severity = .note
            afterSeverity = String(tail.dropFirst("message ".count))
        } else {
            return nil
        }

        guard let colonIdx = afterSeverity.firstIndex(of: ":") else { return nil }
        let code = String(afterSeverity[..<colonIdx]).trimmingCharacters(in: .whitespaces)
        guard code.hasPrefix("TS"), code.count >= 3, code.dropFirst(2).allSatisfy(\.isNumber) else {
            return nil
        }
        let message = String(afterSeverity[afterSeverity.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
        guard !message.isEmpty else { return nil }

        return ParsedLine(
            filePath: filePath,
            line: lineNum,
            column: colNum,
            severity: severity,
            message: message,
            source: .linuxLinter,
            ruleId: code
        )
    }

    /// Parses ESLint compact format:
    /// `file.js: line N, col M, Error - msg (rule)`
    private static func parseESLintCompactLine(_ line: String) -> ParsedLine? {
        guard let lineMarker = line.range(of: ": line ") else { return nil }
        let filePath = String(line[..<lineMarker.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard !filePath.isEmpty else { return nil }

        let rest = String(line[lineMarker.upperBound...])
        guard let colMarker = rest.range(of: ", col ") else { return nil }
        guard let lineNum = Int(String(rest[..<colMarker.lowerBound]).trimmingCharacters(in: .whitespaces)) else {
            return nil
        }

        let afterCol = String(rest[colMarker.upperBound...])
        guard let commaAfterCol = afterCol.firstIndex(of: ",") else { return nil }
        guard let colNum = Int(String(afterCol[..<commaAfterCol]).trimmingCharacters(in: .whitespaces)) else {
            return nil
        }

        let severityAndMsg = String(afterCol[afterCol.index(after: commaAfterCol)...]).trimmingCharacters(in: .whitespaces)
        let severity: LCStudioDiagnosticSeverity
        let rawMsg: String
        if severityAndMsg.hasPrefix("Error - ") {
            severity = .error
            rawMsg = String(severityAndMsg.dropFirst("Error - ".count))
        } else if severityAndMsg.hasPrefix("Warning - ") {
            severity = .warning
            rawMsg = String(severityAndMsg.dropFirst("Warning - ".count))
        } else {
            return nil
        }

        var message = rawMsg.trimmingCharacters(in: .whitespaces)
        var ruleId: String? = nil
        if message.hasSuffix(")"), let openParen = message.lastIndex(of: "(") {
            let candidateRule = String(message[message.index(after: openParen)..<message.index(before: message.endIndex)])
                .trimmingCharacters(in: .whitespaces)
            if !candidateRule.isEmpty && !candidateRule.contains(" ") {
                ruleId = candidateRule
                message = String(message[..<openParen]).trimmingCharacters(in: .whitespaces)
            }
        }
        guard !message.isEmpty else { return nil }

        return ParsedLine(
            filePath: filePath,
            line: lineNum,
            column: colNum,
            severity: severity,
            message: message,
            source: .linuxLinter,
            ruleId: ruleId
        )
    }

    /// Parses Ruff and Pyflakes diagnostics:
    /// `file.py:line:col: E123 msg` or `file.py:line:col: 'os' imported but unused`
    private static func parseRuffOrPyflakesLine(_ line: String) -> ParsedLine? {
        guard let sepRange = line.range(of: ": ") else { return nil }
        let locPrefix = String(line[..<sepRange.lowerBound])
        let (filePath, lineNum, colNum) = splitLocationPrefix(locPrefix)
        guard let filePath, let lineNum, lineNum > 0 else { return nil }

        let body = String(line[sepRange.upperBound...]).trimmingCharacters(in: .whitespaces)
        guard !body.isEmpty else { return nil }

        // Check for Ruff/Flake8 rule code token (e.g. E123, F401, W291, UP035, B006)
        if let firstSpace = body.firstIndex(of: " ") {
            let token = String(body[..<firstSpace])
            let msg = String(body[body.index(after: firstSpace)...]).trimmingCharacters(in: .whitespaces)
            if isRuffRuleCode(token), !msg.isEmpty {
                let isError = token.hasPrefix("E") || token.hasPrefix("F")
                return ParsedLine(
                    filePath: filePath,
                    line: lineNum,
                    column: colNum,
                    severity: isError ? .error : .warning,
                    message: msg,
                    source: .linuxLinter,
                    ruleId: token
                )
            }
        }

        // Pyflakes without rule code — restrict strictly to `.py` files with line[:col]
        if filePath.lowercased().hasSuffix(".py") {
            let lowerBody = body.lowercased()
            let isSyntaxOrUndefined = lowerBody.contains("invalid syntax")
                || lowerBody.contains("syntaxerror")
                || lowerBody.contains("undefined name")
                || lowerBody.contains("indentationerror")
            return ParsedLine(
                filePath: filePath,
                line: lineNum,
                column: colNum,
                severity: isSyntaxOrUndefined ? .error : .warning,
                message: body,
                source: .linuxLinter,
                ruleId: nil
            )
        }

        return nil
    }

    private static func isRuffRuleCode(_ token: String) -> Bool {
        guard token.count >= 2 && token.count <= 10 else { return false }
        let chars = Array(token)
        var letterCount = 0
        while letterCount < chars.count, chars[letterCount].isASCII, chars[letterCount].isUppercase {
            letterCount += 1
        }
        guard letterCount >= 1 && letterCount <= 4 else { return false }
        let digitPart = chars[letterCount...]
        guard !digitPart.isEmpty, digitPart.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return false
        }
        return true
    }

    /// Splits `<path>:<line>:<col>`, `<path>:<line>`, or `<path>` from the right so file paths
    /// containing spaces or colons remain intact.
    private static func splitLocationPrefix(_ prefix: String) -> (filePath: String?, line: Int?, column: Int?) {
        guard !prefix.isEmpty else { return (nil, nil, nil) }

        if let lastColon = prefix.lastIndex(of: ":") {
            let tail1 = String(prefix[prefix.index(after: lastColon)...])
            if let num1 = Int(tail1), num1 >= 0 {
                let before1 = String(prefix[..<lastColon])
                if let secondColon = before1.lastIndex(of: ":") {
                    let tail2 = String(before1[before1.index(after: secondColon)...])
                    if let num2 = Int(tail2), num2 >= 0 {
                        let rawPath = String(before1[..<secondColon]).trimmingCharacters(in: .whitespaces)
                        return (rawPath.isEmpty ? nil : rawPath, num2, num1)
                    }
                }
                let rawPath = before1.trimmingCharacters(in: .whitespaces)
                return (rawPath.isEmpty ? nil : rawPath, num1, nil)
            }
        }

        return (prefix, nil, nil)
    }

    private static func parseLinkerLine(_ line: String) -> (severity: LCStudioDiagnosticSeverity, message: String)? {
        let prefixes = ["ld: ", "ld64: ", "ld64.lld: ", "lld: "]
        guard let matchedPrefix = prefixes.first(where: { line.hasPrefix($0) }) else {
            return nil
        }

        let remainder = String(line.dropFirst(matchedPrefix.count)).trimmingCharacters(in: .whitespaces)
        guard !remainder.isEmpty else { return nil }

        let lower = remainder.lowercased()
        if lower.hasPrefix("warning: ") {
            return (.warning, "ld: \(String(remainder.dropFirst("warning: ".count)).trimmingCharacters(in: .whitespaces))")
        }
        if lower.hasPrefix("note: ") {
            return (.note, "ld: \(String(remainder.dropFirst("note: ".count)).trimmingCharacters(in: .whitespaces))")
        }
        if lower.hasPrefix("error: ") {
            return (.error, "ld: \(String(remainder.dropFirst("error: ".count)).trimmingCharacters(in: .whitespaces))")
        }
        return (.error, "ld: \(remainder)")
    }

    private static func parseBareDiagnosticLine(_ line: String) -> (severity: LCStudioDiagnosticSeverity, message: String)? {
        let bareMarkers: [(prefix: String, severity: LCStudioDiagnosticSeverity)] = [
            ("fatal error: ", .error),
            ("error: ", .error),
            ("warning: ", .warning),
            ("note: ", .note),
        ]
        for marker in bareMarkers {
            if line.hasPrefix(marker.prefix) {
                let msg = String(line.dropFirst(marker.prefix.count)).trimmingCharacters(in: .whitespaces)
                if !msg.isEmpty {
                    return (marker.severity, msg)
                }
            }
        }
        return nil
    }

    // MARK: - Path & ANSI Helpers

    private static func buildNormalizedRootPrefixes(from projectRootPath: String?) -> [String] {
        guard let projectRootPath else { return [] }
        let trimmed = projectRootPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var candidates: [String] = []
        let std = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        let resolved = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL.path

        for path in [trimmed, std, resolved] {
            let clean = path.hasSuffix("/") ? path : path + "/"
            if !candidates.contains(clean) {
                candidates.append(clean)
            }
            if clean.hasPrefix("/private/") {
                let unprefixed = String(clean.dropFirst("/private".count))
                if !candidates.contains(unprefixed) {
                    candidates.append(unprefixed)
                }
            } else if clean.hasPrefix("/var/") || clean.hasPrefix("/tmp/") {
                let prefixed = "/private" + clean
                if !candidates.contains(prefixed) {
                    candidates.append(prefixed)
                }
            }
        }
        // Longest prefixes first for accurate stripping.
        return candidates.sorted { $0.count > $1.count }
    }

    private static func normalizePath(_ rawPath: String, rootPrefixes: [String]) -> String? {
        var path = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if path.isEmpty || path == "<unknown>" || path == "<compiler-generated>" || path == "<stdin>" {
            return nil
        }

        if path.hasPrefix("file://"), let url = URL(string: path) {
            path = url.path
        }

        // Standardize relative path segments (e.g. `/a/b/../c` -> `/a/c`) when absolute
        if path.hasPrefix("/") {
            path = URL(fileURLWithPath: path).standardizedFileURL.path
        }

        for prefix in rootPrefixes {
            if path.hasPrefix(prefix) {
                let relative = String(path.dropFirst(prefix.count))
                return relative.isEmpty ? nil : relative
            }
        }

        while path.hasPrefix("./") {
            path = String(path.dropFirst(2))
        }

        return path.isEmpty ? nil : path
    }

    private static func stripANSIEscapes(_ text: String) -> String {
        guard text.contains("\u{1B}") else { return text }
        var output = ""
        output.reserveCapacity(text.count)
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch == "\u{1B}" {
                let next = text.index(after: index)
                if next < text.endIndex && text[next] == "[" {
                    var cursor = text.index(after: next)
                    while cursor < text.endIndex {
                        let scalar = text[cursor].unicodeScalars.first?.value ?? 0
                        cursor = text.index(after: cursor)
                        if scalar >= 0x40 && scalar <= 0x7E {
                            break
                        }
                    }
                    index = cursor
                    continue
                }
            }
            output.append(ch)
            index = text.index(after: index)
        }
        return output
    }
}
