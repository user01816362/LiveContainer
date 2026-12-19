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

// MARK: - Tier 1 Static Lint Analyzer (Zero Compiler Cost, Nonisolated)

private enum LCStaticLintAnalyzer {
    // Hoisted constant NSRegularExpression instances
    private static let swiftForceTryRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\btry!"#)
    private static let swiftNavViewRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\bNavigationView\b"#)
    private static let swiftUIScreenMainRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\bUIScreen\.main\b"#)
    private static let swiftStrongDelegateRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^\s*(?:(?:public|internal|fileprivate|private|open)\s+)?(var)\s+[A-Za-z_]*[Dd](?:elegate|ataSource)\s*:"#
    )
    private static let swiftLegacyOnChangeRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\.onChange\s*\(\s*of\s*:[^)]*\)\s*\{\s*[A-Za-z_][A-Za-z0-9_]*\s+in\b"#
    )
    private static let swiftEmptyCatchSingleLineRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\bcatch\b[^{]*\{\s*\}"#
    )
    private static let swiftProtocolOrStructRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b(?:protocol|struct)\s+[A-Za-z_]"#
    )
    private static let swiftDispatchRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"DispatchQueue\.[A-Za-z0-9_().]+\.async(?:After)?\b[^{;\n]*\{"#
    )
    private static let swiftTaskDetachedRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"Task\.detached\b[^{;\n]*\{"#
    )
    private static let swiftSelfDotRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\bself\."#)

    private static let objcIdInitRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"-\s*\(\s*(id)\s*\)\s*init\b"#
    )
    private static let objcAssignObjRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"@property\s*\([^)]*\b(assign)\b[^)]*\)\s*(?:[A-Za-z_][A-Za-z0-9_]*\s*(?:<[^>]+>)?\s*\*|id\b)"#
    )
    private static let objcBlockRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\^(?:\s*\([^)]*\))?\s*\{"#
    )
    private static let objcSelfRefRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\bself\.|\[\s*self\b"#
    )

    private static let jsLooseEqRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![=!])(==|!=)(?!=)"#
    )
    private static let jsNullBeforeRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"\bnull\s*$"#)
    private static let jsNullAfterRegex: NSRegularExpression? = try? NSRegularExpression(pattern: #"^\s*null\b"#)
    private static let jsVarDeclRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\b(var)\s+[A-Za-z_$]"#
    )
    private static let reactAsyncUseEffectRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\buseEffect\s*\(\s*async\b"#
    )
    private static let reactHookRegex: NSRegularExpression? = try? NSRegularExpression(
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

    // MARK: - Swift / Swift 6 Static Rules

    private static func lintSwift(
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

    private static func lintCFamily(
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

    private static func lintJSON(filePath: String, content: String) -> [LCStudioDiagnostic] {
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

    private static func lintPlist(filePath: String, content: String) -> [LCStudioDiagnostic] {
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

    private static func lintYAML(filePath: String, content: String) -> [LCStudioDiagnostic] {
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

    private static func lintJSTS(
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

    // MARK: - Text Position Utilities

    private static func extractBalancedBlock(in nsText: NSString, openBraceIndex: Int) -> String? {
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

    private static func computeLineStarts(_ nsText: NSString) -> [Int] {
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

    private static func lineAndColumn(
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

    private static func parseLineCol(from text: String) -> (line: Int, col: Int)? {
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

    private static func parseLineNumber(from text: String) -> Int? {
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
