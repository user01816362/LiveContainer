//
//  LCLiveDiagnosticsEngine.swift
//  LiveContainerSwiftUI
//
//  Xcode-grade 3-tier live IDE lint & diagnostics engine for LiveContainer Builder:
//  - Tier 1 (250ms debounce, zero compiler cost): comment/string-aware structural
//    delimiter/quote checker + Swift/ObjC/C/C++/JSON/Plist/YAML/JS/TS/React/Next.js
//    static lint rules with 1-tap quick-fixes.
//  - Tier 2 (1.4s debounce): background on-device Swift `-typecheck` & Clang
//    `-fsyntax-only` via `LCOnDeviceToolchainAdapter.runLiveSyntaxCheck`.
//  - Tier 3 (1.5s debounce): background Linux OS CLI linters (`tsc`, `eslint`,
//    `ruff` / `py_compile`, `shellcheck`) via `LCLinuxWorkspaceManager.shared.exec`.
//

import Foundation
import Observation

// MARK: - Live Diagnostics Engine

@MainActor
@Observable
final class LCLiveDiagnosticsEngine {
    static let shared = LCLiveDiagnosticsEngine()

    private static let maxLiveLintBytes = 250_000
    private static let maxCachedFiles = 40

    private static let tscRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^([^\(\n]+)\((\d+),(\d+)\):\s*(error|warning)\s+(TS\d+):\s*(.+)$"#
    )
    private static let ruffRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^([^:\n]+):(\d+):(\d+):\s*([A-Z]{1,4}\d{2,4})\s+(.+)$"#
    )
    private static let pyFileRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"File\s+\"([^\"]+)\",\s+line\s+(\d+)"#
    )

    var liveDiagnosticsByFile: [String: [LCStudioDiagnostic]] = [:]
    var isChecking: Bool = false
    var lastCheckLabel: String? = nil
    var staleBuildFiles: Set<String> = []

    @ObservationIgnored private var activeProjectId: String?
    @ObservationIgnored private var sessionEpoch: UInt64 = 0
    @ObservationIgnored private var generationByFile: [String: UInt64] = [:]
    @ObservationIgnored private var fileAccessOrder: [String] = []
    @ObservationIgnored private var tier1Tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var tier2Tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var tier3Tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var tier1Results: [String: [LCStudioDiagnostic]] = [:]
    @ObservationIgnored private var tier2Results: [String: [LCStudioDiagnostic]] = [:]
    @ObservationIgnored private var tier3Results: [String: [LCStudioDiagnostic]] = [:]
    @ObservationIgnored private var activeDeepCheckCount: Int = 0

    private init() {}

    // MARK: - Scheduling

    func scheduleCheck(
        projectId: String,
        filePath: String,
        content: String,
        settings: LCStudioBuildSettings,
        markStale: Bool = true
    ) {
        let normalizedPath = Self.normalizePath(filePath)
        guard !normalizedPath.isEmpty else { return }

        if activeProjectId != projectId {
            resetForProjectSwitch(to: projectId)
        }

        if markStale {
            staleBuildFiles.insert(filePath)
            staleBuildFiles.insert(normalizedPath)
        }

        let nextGen = (generationByFile[normalizedPath] ?? 0) &+ 1
        generationByFile[normalizedPath] = nextGen

        tier1Tasks.removeValue(forKey: normalizedPath)?.cancel()
        tier2Tasks.removeValue(forKey: normalizedPath)?.cancel()
        tier3Tasks.removeValue(forKey: normalizedPath)?.cancel()

        // Guard very large generated files at the top of scheduleCheck so neither Tier 1 nor Tier 2/3
        // freezes the UI or spikes memory. Clear any stale diagnostics for the oversized file.
        if content.utf8.count > Self.maxLiveLintBytes {
            tier1Results.removeValue(forKey: normalizedPath)
            tier2Results.removeValue(forKey: normalizedPath)
            tier3Results.removeValue(forKey: normalizedPath)
            liveDiagnosticsByFile.removeValue(forKey: normalizedPath)
            fileAccessOrder.removeAll { $0 == normalizedPath }
            return
        }

        touchFileInCache(normalizedPath)

        let prefs = LCBuilderGlobalPreferences.shared

        // Tier 1: Fast zero-compiler-cost structural & static lint (250ms debounce)
        if prefs.liveLintEnabled {
            tier1Tasks[normalizedPath] = Task { @MainActor [weak self] in
                defer {
                    if let self, self.generationByFile[normalizedPath] == nextGen {
                        self.tier1Tasks.removeValue(forKey: normalizedPath)
                    }
                }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.generationByFile[normalizedPath] == nextGen else { return }

                let diagnostics = await Task.detached(priority: .userInitiated) {
                    LCStaticLintAnalyzer.analyze(filePath: normalizedPath, content: content)
                }.value

                guard !Task.isCancelled, self.generationByFile[normalizedPath] == nextGen else { return }
                self.tier1Results[normalizedPath] = diagnostics
                self.rebuildLiveDiagnostics(for: normalizedPath)
            }
        } else {
            tier1Results[normalizedPath] = []
            rebuildLiveDiagnostics(for: normalizedPath)
        }

        let ext = (normalizedPath as NSString).pathExtension.lowercased()

        // Tier 2: On-device Swift -typecheck / Clang -fsyntax-only (1.4s debounce)
        let nativeExts: Set<String> = ["swift", "c", "m", "mm", "cpp", "cc", "cxx"]
        if prefs.liveTypecheckEnabled
            && !prefs.lowMemoryMode
            && settings.targetType.requiresIOSSDK
            && !LCStudioBuildManager.shared.isBuilding
            && nativeExts.contains(ext) {
            tier2Tasks[normalizedPath] = Task { @MainActor [weak self] in
                defer {
                    if let self, self.generationByFile[normalizedPath] == nextGen {
                        self.tier2Tasks.removeValue(forKey: normalizedPath)
                    }
                }
                try? await Task.sleep(for: .milliseconds(1_400))
                guard !Task.isCancelled, let self, self.generationByFile[normalizedPath] == nextGen else { return }
                guard LCBuilderGlobalPreferences.shared.liveTypecheckEnabled,
                      !LCBuilderGlobalPreferences.shared.lowMemoryMode,
                      !LCStudioBuildManager.shared.isBuilding else { return }
                guard let sdk = LCSDKManager.shared.resolveSDK(version: settings.sdkVersion) else { return }

                self.cancelOtherDeepChecks(except: normalizedPath)
                let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
                let fileName = (normalizedPath as NSString).lastPathComponent
                let epoch = self.beginDeepCheck(label: "Typechecking \(fileName)…")
                let diagnostics = await LCOnDeviceToolchainAdapter.runLiveSyntaxCheck(
                    projectDir: projectDir,
                    activeFilePath: normalizedPath,
                    activeFileContent: content,
                    settings: settings,
                    sdk: sdk
                )
                self.endDeepCheck(epoch: epoch)

                guard !Task.isCancelled,
                      self.sessionEpoch == epoch,
                      self.generationByFile[normalizedPath] == nextGen else { return }
                self.tier2Results[normalizedPath] = diagnostics
                self.rebuildLiveDiagnostics(for: normalizedPath)
            }
        } else if !prefs.liveTypecheckEnabled {
            tier2Results[normalizedPath] = []
            rebuildLiveDiagnostics(for: normalizedPath)
        }

        // Tier 3: Linux OS CLI linters (1.5s debounce)
        let linuxLintExts: Set<String> = ["ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "sh", "bash"]
        if prefs.liveLinuxLintEnabled
            && !LCStudioBuildManager.shared.isBuilding
            && LCLinuxWorkspaceManager.shared.isRunning
            && linuxLintExts.contains(ext) {
            tier3Tasks[normalizedPath] = Task { @MainActor [weak self] in
                defer {
                    if let self, self.generationByFile[normalizedPath] == nextGen {
                        self.tier3Tasks.removeValue(forKey: normalizedPath)
                    }
                }
                try? await Task.sleep(for: .milliseconds(1_500))
                guard !Task.isCancelled, let self, self.generationByFile[normalizedPath] == nextGen else { return }
                guard LCBuilderGlobalPreferences.shared.liveLinuxLintEnabled,
                      !LCStudioBuildManager.shared.isBuilding,
                      LCLinuxWorkspaceManager.shared.isRunning else { return }

                self.cancelOtherDeepChecks(except: normalizedPath)
                let fileName = (normalizedPath as NSString).lastPathComponent
                let epoch = self.beginDeepCheck(label: "Linting \(fileName)…")
                let diagnostics = await Self.runLinuxCLILint(
                    projectId: projectId,
                    filePath: normalizedPath,
                    ext: ext
                )
                self.endDeepCheck(epoch: epoch)

                guard !Task.isCancelled,
                      self.sessionEpoch == epoch,
                      self.generationByFile[normalizedPath] == nextGen else { return }
                self.tier3Results[normalizedPath] = diagnostics
                self.rebuildLiveDiagnostics(for: normalizedPath)
            }
        } else if !prefs.liveLinuxLintEnabled {
            tier3Results[normalizedPath] = []
            rebuildLiveDiagnostics(for: normalizedPath)
        }
    }

    @MainActor
    func cancelDeepChecksForBuild() {
        sessionEpoch &+= 1
        for task in tier2Tasks.values { task.cancel() }
        for task in tier3Tasks.values { task.cancel() }
        tier2Tasks.removeAll()
        tier3Tasks.removeAll()
        activeDeepCheckCount = 0
        isChecking = false
        lastCheckLabel = nil
    }

    // MARK: - Merging & Stale State

    func mergedDiagnostics(
        for projectId: String,
        filePath: String,
        buildDiagnostics: [LCStudioDiagnostic]
    ) -> [LCStudioDiagnostic] {
        let normalizedPath = Self.normalizePath(filePath)
        let liveDiags: [LCStudioDiagnostic]
        if activeProjectId == nil || activeProjectId == projectId {
            liveDiags = liveDiagnosticsByFile[normalizedPath] ?? liveDiagnosticsByFile[filePath] ?? []
        } else {
            liveDiags = []
        }

        let taggedBuild = buildDiagnostics.map { diag -> LCStudioDiagnostic in
            if diag.source != nil { return diag }
            return LCStudioDiagnostic(
                id: diag.id,
                filePath: diag.filePath,
                line: diag.line,
                column: diag.column,
                severity: diag.severity,
                message: diag.message,
                source: .build,
                ruleId: diag.ruleId,
                endLine: diag.endLine,
                endColumn: diag.endColumn,
                quickFixTitle: diag.quickFixTitle,
                quickFixReplacement: diag.quickFixReplacement
            )
        }

        return Self.deduplicateAndSort(liveDiags + taggedBuild)
    }

    func isStale(filePath: String) -> Bool {
        staleBuildFiles.contains(filePath) || staleBuildFiles.contains(Self.normalizePath(filePath))
    }

    func clearStaleFlag(for filePath: String) {
        staleBuildFiles.remove(filePath)
        staleBuildFiles.remove(Self.normalizePath(filePath))
    }

    func clearAllStaleFlags() {
        staleBuildFiles.removeAll()
    }

    // MARK: - Quick-Fix Application

    /// Applies a diagnostic's `quickFixReplacement` to `content` using its 1-based `(line, column, endLine, endColumn)` span.
    static func applyQuickFix(_ diagnostic: LCStudioDiagnostic, to content: String) -> String? {
        guard let replacement = diagnostic.quickFixReplacement,
              let startLine = diagnostic.line, startLine > 0 else {
            return nil
        }

        let nsContent = content as NSString
        let totalLength = nsContent.length
        let lineStarts = computeLineStarts(nsContent)
        guard startLine <= lineStarts.count else { return nil }

        func lineContentEnd(for oneBasedLine: Int) -> Int {
            let lineStart = lineStarts[oneBasedLine - 1]
            var lineEnd = (oneBasedLine < lineStarts.count) ? lineStarts[oneBasedLine] : totalLength
            if lineEnd > lineStart && nsContent.character(at: lineEnd - 1) == 0x0A {
                lineEnd -= 1
            }
            if lineEnd > lineStart && nsContent.character(at: lineEnd - 1) == 0x0D {
                lineEnd -= 1
            }
            return lineEnd
        }

        let startLineStart = lineStarts[startLine - 1]
        let startLineContentEnd = lineContentEnd(for: startLine)

        let startCol = max(1, diagnostic.column ?? 1)
        let startOffset = min(startLineStart + (startCol - 1), startLineContentEnd)

        let endOffset: Int
        if let endLine = diagnostic.endLine {
            // Require endLine to be strictly within valid line bounds; never fall through to another line.
            guard endLine >= startLine, endLine <= lineStarts.count else { return nil }
            let endLineStart = lineStarts[endLine - 1]
            let endLineContentEnd = lineContentEnd(for: endLine)
            if let endCol = diagnostic.endColumn {
                guard endCol > 0 else { return nil }
                let clampedEnd = min(endLineStart + (endCol - 1), endLineContentEnd)
                guard clampedEnd >= startOffset else { return nil }
                endOffset = clampedEnd
            } else {
                endOffset = max(startOffset, endLineContentEnd)
            }
        } else if let endCol = diagnostic.endColumn {
            guard endCol > 0 else { return nil }
            let clampedEnd = min(startLineStart + (endCol - 1), startLineContentEnd)
            guard clampedEnd >= startOffset else { return nil }
            endOffset = clampedEnd
        } else {
            endOffset = max(startOffset, startLineContentEnd)
        }

        // Validate UTF-16 boundaries so we never split a surrogate pair (low surrogate 0xDC00...0xDFFF).
        func landsOnLowSurrogate(_ offset: Int) -> Bool {
            guard offset >= 0, offset < totalLength else { return false }
            let codeUnit = nsContent.character(at: offset)
            return codeUnit >= 0xDC00 && codeUnit <= 0xDFFF
        }
        guard !landsOnLowSurrogate(startOffset), !landsOnLowSurrogate(endOffset) else {
            return nil
        }

        let range = NSRange(location: startOffset, length: max(0, endOffset - startOffset))
        return nsContent.replacingCharacters(in: range, with: replacement)
    }

    // MARK: - Internal Helpers

    private func resetForProjectSwitch(to projectId: String) {
        sessionEpoch &+= 1
        for task in tier1Tasks.values { task.cancel() }
        for task in tier2Tasks.values { task.cancel() }
        for task in tier3Tasks.values { task.cancel() }
        tier1Tasks.removeAll()
        tier2Tasks.removeAll()
        tier3Tasks.removeAll()
        tier1Results.removeAll()
        tier2Results.removeAll()
        tier3Results.removeAll()
        generationByFile.removeAll()
        fileAccessOrder.removeAll()
        liveDiagnosticsByFile.removeAll()
        staleBuildFiles.removeAll()
        activeDeepCheckCount = 0
        isChecking = false
        lastCheckLabel = nil
        activeProjectId = projectId
    }

    private func cancelOtherDeepChecks(except normalizedPath: String) {
        for (path, task) in tier2Tasks where path != normalizedPath {
            task.cancel()
            tier2Tasks.removeValue(forKey: path)
        }
        for (path, task) in tier3Tasks where path != normalizedPath {
            task.cancel()
            tier3Tasks.removeValue(forKey: path)
        }
    }

    private func touchFileInCache(_ normalizedPath: String) {
        if let existingIdx = fileAccessOrder.firstIndex(of: normalizedPath) {
            fileAccessOrder.remove(at: existingIdx)
        }
        fileAccessOrder.append(normalizedPath)
        evictOverflowCacheEntries(preserving: normalizedPath)
    }

    private func evictOverflowCacheEntries(preserving currentPath: String) {
        while fileAccessOrder.count > Self.maxCachedFiles {
            let oldest = fileAccessOrder.removeFirst()
            if oldest == currentPath {
                fileAccessOrder.append(oldest)
                break
            }
            tier1Tasks.removeValue(forKey: oldest)?.cancel()
            tier2Tasks.removeValue(forKey: oldest)?.cancel()
            tier3Tasks.removeValue(forKey: oldest)?.cancel()
            tier1Results.removeValue(forKey: oldest)
            tier2Results.removeValue(forKey: oldest)
            tier3Results.removeValue(forKey: oldest)
            liveDiagnosticsByFile.removeValue(forKey: oldest)
            generationByFile.removeValue(forKey: oldest)
        }
    }

    private func beginDeepCheck(label: String) -> UInt64 {
        activeDeepCheckCount += 1
        isChecking = true
        lastCheckLabel = label
        return sessionEpoch
    }

    private func endDeepCheck(epoch: UInt64) {
        guard epoch == sessionEpoch else { return }
        activeDeepCheckCount = max(0, activeDeepCheckCount - 1)
        if activeDeepCheckCount == 0 {
            isChecking = false
            lastCheckLabel = nil
        }
    }

    private func rebuildLiveDiagnostics(for normalizedPath: String) {
        touchFileInCache(normalizedPath)
        let combined = (tier2Results[normalizedPath] ?? [])
            + (tier3Results[normalizedPath] ?? [])
            + (tier1Results[normalizedPath] ?? [])
        let merged = Self.deduplicateAndSort(combined)
        if merged.isEmpty {
            liveDiagnosticsByFile.removeValue(forKey: normalizedPath)
        } else {
            liveDiagnosticsByFile[normalizedPath] = merged
        }
    }

    private static func sourcePriority(_ source: LCStudioDiagnosticSource?) -> Int {
        switch source {
        case .liveTypecheck: return 4
        case .build, .none: return 3
        case .linuxLinter: return 2
        case .staticLint: return 1
        }
    }

    private static func severityRank(_ severity: LCStudioDiagnosticSeverity) -> Int {
        switch severity {
        case .error: return 3
        case .warning: return 2
        case .note: return 1
        }
    }

    private static func deduplicateAndSort(_ diagnostics: [LCStudioDiagnostic]) -> [LCStudioDiagnostic] {
        guard !diagnostics.isEmpty else { return [] }

        // Sort highest source priority first so compiler/typecheck diagnostics win deduplication.
        let ordered = diagnostics.sorted { lhs, rhs in
            let lp = sourcePriority(lhs.source)
            let rp = sourcePriority(rhs.source)
            if lp != rp { return lp > rp }
            let ls = severityRank(lhs.severity)
            let rs = severityRank(rhs.severity)
            if ls != rs { return ls > rs }
            return (lhs.line ?? Int.max) < (rhs.line ?? Int.max)
        }

        struct Key: Hashable {
            let line: Int?
            let normalizedMessage: String
        }

        var seen = Set<Key>()
        var compilerErrorLines = Set<Int>()
        var result: [LCStudioDiagnostic] = []
        result.reserveCapacity(ordered.count)

        for diag in ordered {
            let normMsg = diag.message
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let key = Key(line: diag.line, normalizedMessage: normMsg)
            guard seen.insert(key).inserted else { continue }

            // If compiler/typecheck already reported a syntax error on this line, suppress duplicate
            // low-priority structural static lint error on the exact same line.
            if diag.source == .liveTypecheck || diag.source == .build || diag.source == nil {
                if diag.severity == .error, let line = diag.line {
                    compilerErrorLines.insert(line)
                }
            } else if diag.source == .staticLint,
                      diag.severity == .error,
                      let line = diag.line,
                      let ruleId = diag.ruleId,
                      ruleId.hasPrefix("syntax."),
                      compilerErrorLines.contains(line) {
                continue
            }

            result.append(diag)
        }

        return result.sorted { lhs, rhs in
            let ll = lhs.line ?? Int.max
            let rl = rhs.line ?? Int.max
            if ll != rl { return ll < rl }
            let lc = lhs.column ?? Int.max
            let rc = rhs.column ?? Int.max
            if lc != rc { return lc < rc }
            return severityRank(lhs.severity) > severityRank(rhs.severity)
        }
    }

    private static func normalizePath(_ path: String) -> String {
        var cleaned = path
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\", with: "/")
        while cleaned.hasPrefix("./") {
            cleaned = String(cleaned.dropFirst(2))
        }
        while cleaned.hasPrefix("/") {
            cleaned = String(cleaned.dropFirst())
        }
        return cleaned
    }

    private static func computeLineStarts(_ nsString: NSString) -> [Int] {
        let length = nsString.length
        var starts: [Int] = [0]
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
        return starts
    }

    // MARK: - Tier 3: Linux OS CLI Linters

    private static func runLinuxCLILint(
        projectId: String,
        filePath: String,
        ext: String
    ) async -> [LCStudioDiagnostic] {
        let guestProjectDir = "/mnt/projects/\(projectId)"
        let quotedFile = shellSingleQuote(filePath)
        let command: String

        switch ext {
        case "ts", "tsx":
            command = """
            if [ -x ./node_modules/.bin/tsc ] && [ -f tsconfig.json ]; then
              ./node_modules/.bin/tsc --noEmit --pretty false 2>&1 || true
            elif command -v tsc >/dev/null 2>&1 && [ -f tsconfig.json ]; then
              tsc --noEmit --pretty false 2>&1 || true
            fi
            if [ -x ./node_modules/.bin/eslint ]; then
              ./node_modules/.bin/eslint -f compact \(quotedFile) 2>&1 || true
            elif command -v eslint >/dev/null 2>&1; then
              eslint -f compact \(quotedFile) 2>&1 || true
            fi
            """
        case "js", "jsx", "mjs", "cjs":
            command = """
            if [ -x ./node_modules/.bin/eslint ]; then
              ./node_modules/.bin/eslint -f compact \(quotedFile) 2>&1 || true
            elif command -v eslint >/dev/null 2>&1; then
              eslint -f compact \(quotedFile) 2>&1 || true
            elif command -v node >/dev/null 2>&1; then
              node --check \(quotedFile) 2>&1 || true
            fi
            """
        case "py":
            command = """
            if [ -x ./.venv/bin/ruff ]; then
              ./.venv/bin/ruff check --output-format=concise \(quotedFile) 2>&1 || true
            elif command -v ruff >/dev/null 2>&1; then
              ruff check --output-format=concise \(quotedFile) 2>&1 || true
            elif command -v python3 >/dev/null 2>&1; then
              python3 -m py_compile \(quotedFile) 2>&1 || true
            fi
            """
        case "sh", "bash":
            command = """
            if command -v shellcheck >/dev/null 2>&1; then
              shellcheck -f gcc \(quotedFile) 2>&1 || true
            else
              sh -n \(quotedFile) 2>&1 || true
            fi
            """
        default:
            return []
        }

        guard let execResult = try? await LCLinuxWorkspaceManager.shared.exec(
            command: command,
            workingDirectory: guestProjectDir,
            timeoutSeconds: 12
        ) else {
            return []
        }

        let combined = [execResult.stdout, execResult.stderr]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return []
        }

        return parseLinuxLinterOutput(
            combined,
            guestProjectDir: guestProjectDir,
            targetFilePath: filePath
        )
    }

    private static func parseLinuxLinterOutput(
        _ output: String,
        guestProjectDir: String,
        targetFilePath: String
    ) -> [LCStudioDiagnostic] {
        var diagnostics: [LCStudioDiagnostic] = []

        // 1. Standard gcc/clang/shellcheck/eslint-unix format via LCDiagnosticsParser
        let standard = LCDiagnosticsParser.parse(output, projectRootPath: guestProjectDir)
        for diag in standard {
            let normPath = diag.filePath.map(normalizePath)
            if let normPath, !normPath.isEmpty,
               normPath != targetFilePath,
               !normPath.hasSuffix("/\(targetFilePath)"),
               !targetFilePath.hasSuffix("/\(normPath)") {
                continue
            }
            diagnostics.append(LCStudioDiagnostic(
                filePath: targetFilePath,
                line: diag.line,
                column: diag.column,
                severity: diag.severity,
                message: diag.message,
                source: .linuxLinter,
                ruleId: diag.ruleId,
                endLine: diag.endLine,
                endColumn: diag.endColumn
            ))
        }

        // 2. TypeScript `tsc` format: `src/App.tsx(12,5): error TS2322: Type ...`
        // 3. Ruff concise format: `app.py:12:5: F401 `os` imported but unused`
        // 4. Python `py_compile` traceback: `  File "app.py", line 12` followed by `SyntaxError: ...`
        let lines = output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")

        var pendingPyLine: Int? = nil
        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let nsLine = trimmed as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)

            if let match = Self.tscRegex?.firstMatch(in: trimmed, range: fullRange), match.numberOfRanges == 7 {
                let rawPath = normalizePath(nsLine.substring(with: match.range(at: 1))
                    .replacingOccurrences(of: guestProjectDir + "/", with: ""))
                if rawPath == targetFilePath || rawPath.hasSuffix("/\(targetFilePath)") || targetFilePath.hasSuffix("/\(rawPath)") {
                    let line = Int(nsLine.substring(with: match.range(at: 2)))
                    let col = Int(nsLine.substring(with: match.range(at: 3)))
                    let sevStr = nsLine.substring(with: match.range(at: 4)).lowercased()
                    let ruleId = nsLine.substring(with: match.range(at: 5))
                    let msg = nsLine.substring(with: match.range(at: 6))
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: targetFilePath,
                        line: line,
                        column: col,
                        severity: sevStr == "warning" ? .warning : .error,
                        message: msg,
                        source: .linuxLinter,
                        ruleId: ruleId
                    ))
                }
                continue
            }

            if let match = Self.ruffRegex?.firstMatch(in: trimmed, range: fullRange), match.numberOfRanges == 6 {
                let rawPath = normalizePath(nsLine.substring(with: match.range(at: 1))
                    .replacingOccurrences(of: guestProjectDir + "/", with: ""))
                if rawPath == targetFilePath || rawPath.hasSuffix("/\(targetFilePath)") || targetFilePath.hasSuffix("/\(rawPath)") {
                    let line = Int(nsLine.substring(with: match.range(at: 2)))
                    let col = Int(nsLine.substring(with: match.range(at: 3)))
                    let ruleId = nsLine.substring(with: match.range(at: 4))
                    let msg = nsLine.substring(with: match.range(at: 5))
                    let isError = ruleId.hasPrefix("E9") || ruleId == "F821" || ruleId == "F823"
                    diagnostics.append(LCStudioDiagnostic(
                        filePath: targetFilePath,
                        line: line,
                        column: col,
                        severity: isError ? .error : .warning,
                        message: msg,
                        source: .linuxLinter,
                        ruleId: "ruff.\(ruleId)"
                    ))
                }
                continue
            }

            if let match = Self.pyFileRegex?.firstMatch(in: trimmed, range: fullRange), match.numberOfRanges == 3 {
                let rawPath = normalizePath(nsLine.substring(with: match.range(at: 1))
                    .replacingOccurrences(of: guestProjectDir + "/", with: ""))
                if rawPath == targetFilePath || rawPath.hasSuffix("/\(targetFilePath)") || targetFilePath.hasSuffix("/\(rawPath)") {
                    pendingPyLine = Int(nsLine.substring(with: match.range(at: 2)))
                }
                continue
            }

            if let pyLine = pendingPyLine,
               (trimmed.hasPrefix("SyntaxError:") || trimmed.hasPrefix("IndentationError:") || trimmed.hasPrefix("TabError:")) {
                diagnostics.append(LCStudioDiagnostic(
                    filePath: targetFilePath,
                    line: pyLine,
                    column: 1,
                    severity: .error,
                    message: trimmed,
                    source: .linuxLinter,
                    ruleId: "python.syntax"
                ))
                pendingPyLine = nil
            }
        }

        return deduplicateAndSort(diagnostics)
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }
}
