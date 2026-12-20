//
//  LCDumpReaderAndWriters.swift
//  LiveContainerSwiftUI
//
//  Path safety validation, bounded streaming text reader, dump utility
//  helpers, and buffered FileHandle line/JSONL writers.
//

import CryptoKit
import Foundation

extension LCDumpStore {

    // MARK: - Path Validation & Bounded Text Reading

    nonisolated static func validateSingleComponent(_ component: String) throws {
        guard !component.isEmpty,
              component != ".",
              component != "..",
              !component.contains("/"),
              !component.contains("\\"),
              !component.contains("\0"),
              !component.hasPrefix(".") else {
            throw LCDumpStoreError.invalidRelativePath(component)
        }
    }

    nonisolated static func validatedDumpDirectory(
        for dumpId: String,
        baseDir: URL,
        mustExist: Bool
    ) throws -> URL {
        guard !dumpId.isEmpty,
              dumpId != ".",
              dumpId != "..",
              !dumpId.contains("/"),
              !dumpId.contains("\\"),
              !dumpId.contains("\0"),
              !dumpId.hasPrefix(".") else {
            throw LCDumpStoreError.invalidDumpId(dumpId)
        }

        let candidate = baseDir.appendingPathComponent(dumpId, isDirectory: true)
        let fm = FileManager.default

        if mustExist {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue else {
                throw LCDumpStoreError.dumpNotFound(dumpId)
            }
            let canonicalBase = baseDir.resolvingSymlinksInPath().standardizedFileURL.path
            let basePrefix = canonicalBase.hasSuffix("/") ? canonicalBase : canonicalBase + "/"
            let canonicalCandidate = candidate.resolvingSymlinksInPath().standardizedFileURL.path
            guard canonicalCandidate.hasPrefix(basePrefix) else {
                throw LCDumpStoreError.invalidDumpId(dumpId)
            }
        }

        return candidate
    }

    /// Resolves `relativePath` strictly inside `dumpDir`, rejecting `..`, absolute paths,
    /// non-regular files, and symlinks pointing outside `dumpDir`.
    nonisolated static func resolveSafeRelativeFileURL(
        relativePath: String,
        inside dumpDir: URL
    ) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("\\"),
              !trimmed.contains("\0") else {
            throw LCDumpStoreError.invalidRelativePath(relativePath)
        }

        let slashParts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        let backslashParts = trimmed.split(separator: "\\", omittingEmptySubsequences: false)
        for part in slashParts + backslashParts {
            if part == ".." || part == "." {
                throw LCDumpStoreError.invalidRelativePath(relativePath)
            }
        }

        let candidate = dumpDir.appendingPathComponent(trimmed)
        let fm = FileManager.default
        guard fm.fileExists(atPath: candidate.path) else {
            throw LCDumpStoreError.fileNotFound(relativePath)
        }

        let canonicalRoot = dumpDir.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        let canonicalTarget = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard canonicalTarget.hasPrefix(rootPrefix) else {
            throw LCDumpStoreError.invalidRelativePath(relativePath)
        }

        let resourceValues = try candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard resourceValues.isSymbolicLink != true, resourceValues.isRegularFile == true else {
            throw LCDumpStoreError.invalidRelativePath(relativePath)
        }

        return candidate
    }

    /// Streams lines `[startLine, startLine + maxLines)` using bounded 64 KiB reads so
    /// multi-megabyte JSONL files never spike memory, and accurately reports `hasMore`
    /// across both exact line-count and 2 MiB output-size boundaries.
    nonisolated static func readTextPage(
        at url: URL,
        startLine: Int,
        maxLines: Int,
        maxOutputBytes: Int = 2 * 1024 * 1024
    ) throws -> LCDumpTextPage {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let newline: UInt8 = 0x0A
        let carriageReturn: UInt8 = 0x0D
        let endLineExclusive = startLine + maxLines

        var currentLineNumber = 1
        var collectedLines: [String] = []
        collectedLines.reserveCapacity(min(maxLines, 512))
        var collectedBytes = 0
        var pending = Data()
        pending.reserveCapacity(4_096)

        func flushLine(_ bytes: Data) -> (shouldContinue: Bool, hitBytes: Bool) {
            defer { currentLineNumber += 1 }
            guard currentLineNumber >= startLine else {
                return (true, false)
            }
            var trimmedBytes = bytes
            if trimmedBytes.last == carriageReturn {
                trimmedBytes.removeLast()
            }
            let line = String(decoding: trimmedBytes, as: UTF8.self)
            collectedLines.append(line)
            collectedBytes += trimmedBytes.count + 1
            let hitBytes = collectedBytes >= maxOutputBytes
            let reachedLineCap = (currentLineNumber + 1 >= endLineExclusive)
            return (!reachedLineCap && !hitBytes, hitBytes)
        }

        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty else {
                break
            }

            var cursor = chunk.startIndex
            while cursor < chunk.endIndex {
                if let nlIdx = chunk[cursor...].firstIndex(of: newline) {
                    if currentLineNumber >= startLine {
                        let remainingAllowance = max(0, maxOutputBytes - pending.count)
                        pending.append(contentsOf: chunk[cursor..<nlIdx].prefix(remainingAllowance))
                    }
                    let outcome = flushLine(pending)
                    pending.removeAll(keepingCapacity: true)
                    cursor = chunk.index(after: nlIdx)
                    if !outcome.shouldContinue {
                        let hasUnreadInChunk = cursor < chunk.endIndex
                        let hasMoreBytes: Bool
                        if hasUnreadInChunk {
                            hasMoreBytes = true
                        } else if let peek = try handle.read(upToCount: 1), !peek.isEmpty {
                            hasMoreBytes = true
                        } else {
                            hasMoreBytes = false
                        }
                        return LCDumpTextPage(
                            text: collectedLines.joined(separator: "\n"),
                            lineCount: collectedLines.count,
                            nextStartLine: startLine + collectedLines.count,
                            hasMore: hasMoreBytes,
                            hitByteLimit: outcome.hitBytes
                        )
                    }
                } else {
                    if currentLineNumber >= startLine {
                        let remainingAllowance = max(0, maxOutputBytes - pending.count)
                        pending.append(contentsOf: chunk[cursor...].prefix(remainingAllowance))
                    }
                    break
                }
            }
        }

        var hitBytes = false
        if !pending.isEmpty && currentLineNumber >= startLine && currentLineNumber < endLineExclusive {
            let outcome = flushLine(pending)
            hitBytes = outcome.hitBytes
        }

        return LCDumpTextPage(
            text: collectedLines.joined(separator: "\n"),
            lineCount: collectedLines.count,
            nextStartLine: startLine + collectedLines.count,
            hasMore: false,
            hitByteLimit: hitBytes
        )
    }

    // MARK: - Utility Helpers

    nonisolated static func buildObjCFTSBody(
        headerLine: String,
        protocols: [String],
        properties: [String],
        methods: [String]
    ) -> String {
        var parts: [String] = [headerLine]
        if !protocols.isEmpty {
            parts.append("<\(protocols.prefix(16).joined(separator: ", "))>")
        }
        if !properties.isEmpty {
            parts.append("props: \(properties.prefix(48).joined(separator: " "))")
        }
        if !methods.isEmpty {
            parts.append("methods: \(methods.prefix(128).joined(separator: " "))")
        }
        let combined = parts.joined(separator: " | ")
        return combined.count <= 4_000 ? combined : String(combined.prefix(4_000))
    }

    nonisolated static func extractHighlightEntitlements(from entries: [LCDumpStoredEntitlement]) -> [String] {
        let priorityExact: Set<String> = [
            "get-task-allow",
            "aps-environment",
            "keychain-access-groups",
            "com.apple.security.application-groups",
            "com.apple.developer.associated-domains",
            "com.apple.developer.icloud-container-identifiers",
            "com.apple.developer.applesignin",
            "com.apple.developer.in-app-payments",
            "com.apple.developer.healthkit",
            "com.apple.developer.default-data-protection",
            "com.apple.developer.kernel.increased-memory-limit",
            "com.apple.developer.kernel.extended-virtual-addressing",
            "platform-application",
            "task_for_pid-allow"
        ]
        let priorityPrefixes = [
            "com.apple.private.",
            "com.apple.developer.networking.",
            "com.apple.developer.driverkit.",
            "com.apple.security.cs."
        ]

        var highlights: [String] = []
        for entry in entries {
            if entry.key == "get-task-allow" && entry.value.lowercased() == "false" {
                continue
            }
            let isPriority = priorityExact.contains(entry.key)
                || priorityPrefixes.contains(where: { entry.key.hasPrefix($0) })
            if isPriority {
                let shortVal = entry.value.count <= 48 ? entry.value : String(entry.value.prefix(45)) + "…"
                highlights.append("\(entry.key) = \(shortVal)")
            }
        }

        if highlights.isEmpty {
            for entry in entries.prefix(6) {
                let shortVal = entry.value.count <= 48 ? entry.value : String(entry.value.prefix(45)) + "…"
                highlights.append("\(entry.key) = \(shortVal)")
            }
        }

        return Array(highlights.prefix(12))
    }

    nonisolated static func parseEntitlementSummary(fromXML xml: String) -> [LCDumpStoredEntitlement] {
        guard let data = xml.data(using: .utf8),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return []
        }
        return dict.keys.sorted().map { key in
            LCDumpStoredEntitlement(key: key, value: describePlistValue(dict[key]))
        }
    }

    nonisolated private static func describePlistValue(_ value: Any?) -> String {
        switch value {
        case let bool as Bool:
            return bool ? "true" : "false"
        case let str as String:
            return str
        case let num as NSNumber:
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        case let arr as [Any]:
            return arr.map { describePlistValue($0) }.joined(separator: ", ")
        case let dict as [String: Any]:
            return "{\(dict.count) keys}"
        case let data as Data:
            return "<\(data.count) bytes>"
        default:
            return ""
        }
    }

    nonisolated static func parseMobileProvisionToJSON(at url: URL) -> Data? {
        guard FileManager.default.fileExists(atPath: url.path),
              let rawData = try? Data(contentsOf: url),
              rawData.count <= 4 * 1024 * 1024,
              let startRange = rawData.range(of: Data("<plist".utf8)),
              let endRange = rawData.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<rawData.endIndex) else {
            return nil
        }
        let xmlData = Data(rawData[startRange.lowerBound..<endRange.upperBound])
        guard let plistObj = try? PropertyListSerialization.propertyList(from: xmlData, format: nil) else {
            return nil
        }
        let iso = ISO8601DateFormatter()
        let jsonSafe = sanitizePlistForJSON(plistObj, isoFormatter: iso)
        guard JSONSerialization.isValidJSONObject(jsonSafe) else { return nil }
        return try? JSONSerialization.data(withJSONObject: jsonSafe, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    nonisolated private static func sanitizePlistForJSON(_ obj: Any, isoFormatter: ISO8601DateFormatter) -> Any {
        switch obj {
        case let dict as [String: Any]:
            var out: [String: Any] = [:]
            for (k, v) in dict {
                out[k] = sanitizePlistForJSON(v, isoFormatter: isoFormatter)
            }
            return out
        case let arr as [Any]:
            return arr.map { sanitizePlistForJSON($0, isoFormatter: isoFormatter) }
        case let date as Date:
            return isoFormatter.string(from: date)
        case let data as Data:
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return [
                "byteCount": data.count,
                "sha256": digest
            ]
        case let str as String:
            return str
        case let num as NSNumber:
            return num
        default:
            return String(describing: obj)
        }
    }

    nonisolated static func calculateDirectoryStats(at directoryURL: URL) -> LCDumpStorageStats {
        let fm = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]
        guard let enumerator = fm.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [],
            errorHandler: nil
        ) else {
            return .zero
        }

        var totalBytes: Int64 = 0
        var prunableBytes: Int64 = 0
        var fileCount = 0

        while let fileURL = enumerator.nextObject() as? URL {
            guard let rv = try? fileURL.resourceValues(forKeys: resourceKeys),
                  rv.isSymbolicLink != true,
                  rv.isRegularFile == true else {
                continue
            }
            let size = Int64(rv.totalFileAllocatedSize ?? rv.fileAllocatedSize ?? rv.fileSize ?? 0)
            totalBytes += size
            fileCount += 1
            if LCDumpSearchIndex.prunableCacheFileNames.contains(fileURL.lastPathComponent) {
                prunableBytes += size
            }
        }

        return LCDumpStorageStats(
            totalBytes: totalBytes,
            prunableCacheBytes: prunableBytes,
            fileCount: fileCount
        )
    }

    nonisolated static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try LCDumpJSON.makePrettyEncoder().encode(value)
        try data.write(to: url, options: .atomic)
    }

    nonisolated static func computeSourceRelativePath(
        sourceURL: URL,
        docRoot: URL,
        groupDocRoot: URL,
        moduleRoot: URL,
        groupModuleRoot: URL,
        extraRoot: URL? = nil
    ) -> String {
        let candidates = [
            sourceURL.standardizedFileURL.path,
            sourceURL.resolvingSymlinksInPath().standardizedFileURL.path
        ]
        var roots: [URL] = [docRoot, groupDocRoot, moduleRoot, groupModuleRoot]
        if let extraRoot {
            roots.append(extraRoot)
        }
        for root in roots {
            let rootPaths = [
                root.standardizedFileURL.path,
                root.resolvingSymlinksInPath().standardizedFileURL.path
            ]
            for sourcePath in candidates {
                for rootPath in rootPaths {
                    let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
                    if sourcePath.hasPrefix(prefix) {
                        let relative = String(sourcePath.dropFirst(prefix.count))
                        if !relative.isEmpty {
                            return relative
                        }
                    }
                }
            }
        }
        // Preserve full standardized path for sources outside known roots so "Re-dump Keeping Notes" can locate them.
        return sourceURL.standardizedFileURL.path
    }

    nonisolated static func generateUniqueDumpId(
        bundleIdentifier: String,
        displayName: String,
        version: String,
        date: Date,
        baseDir: URL
    ) -> String {
        let baseLabel = bundleIdentifier.isEmpty ? displayName : bundleIdentifier
        let cleanLabel = String(sanitizedPathComponent(baseLabel, fallback: "app").prefix(48))
        let cleanVer = String(sanitizedPathComponent(version, fallback: "v0").prefix(20))

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let timestamp = formatter.string(from: date)

        let candidate = "\(cleanLabel)_\(cleanVer)_\(timestamp)"
        let fm = FileManager.default
        if !fm.fileExists(atPath: baseDir.appendingPathComponent(candidate).path) {
            return candidate
        }
        var suffix = 2
        while true {
            let next = "\(candidate)-\(suffix)"
            if !fm.fileExists(atPath: baseDir.appendingPathComponent(next).path) {
                return next
            }
            suffix += 1
        }
    }

    nonisolated static func makeUniqueTargetSlug(
        for target: LCMachOTargetItem,
        seenLowercased: inout Set<String>
    ) -> String {
        let rawStem: String
        switch target.kind {
        case .appExecutable, .standalone:
            rawStem = "main"
        case .framework:
            let base = (target.displayName as NSString).deletingPathExtension
            rawStem = "framework_\(sanitizedPathComponent(base, fallback: "framework"))"
        case .plugin:
            let base = (target.displayName as NSString).deletingPathExtension
            rawStem = "plugin_\(sanitizedPathComponent(base, fallback: "plugin"))"
        case .dylib:
            let base = (target.displayName as NSString).deletingPathExtension
            rawStem = "dylib_\(sanitizedPathComponent(base, fallback: "dylib"))"
        }

        let stem = String(rawStem.prefix(64))
        if seenLowercased.insert(stem.lowercased()).inserted {
            return stem
        }
        var suffix = 2
        while true {
            let candidate = "\(stem)_\(suffix)"
            if seenLowercased.insert(candidate.lowercased()).inserted {
                return candidate
            }
            suffix += 1
        }
    }

    nonisolated static func sanitizedPathComponent(_ raw: String, fallback: String) -> String {
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(raw.unicodeScalars.count)
        var lastWasUnderscore = false
        for scalar in raw.unicodeScalars {
            let isAllowed = (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar == "-" || scalar == "_" || scalar == "."
            if isAllowed {
                scalars.append(scalar)
                lastWasUnderscore = (scalar == "_")
            } else if !lastWasUnderscore {
                scalars.append("_")
                lastWasUnderscore = true
            }
        }
        var cleaned = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: CharacterSet(charactersIn: "._"))
        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: "_")
        }
        return cleaned.isEmpty ? fallback : String(cleaned.prefix(96))
    }

    nonisolated static func sanitizedFilename(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
        var cleaned = raw.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: "_")
        }
        return cleaned.isEmpty ? "Item" : String(cleaned.prefix(100))
    }

    nonisolated static func uniqueFilename(
        stem: String,
        ext: String,
        seenLowercased: inout Set<String>
    ) -> String {
        let base = "\(stem).\(ext)"
        if seenLowercased.insert(base.lowercased()).inserted {
            return base
        }
        var suffix = 2
        while true {
            let candidate = "\(stem)_\(suffix).\(ext)"
            if seenLowercased.insert(candidate.lowercased()).inserted {
                return candidate
            }
            suffix += 1
        }
    }
}


// MARK: - Streaming Buffered FileHandle Writers

/// Memory-bounded lazy UTF-8 line writer backed by `FileHandle` (flushes every 64 KiB).
/// Delays creating the destination file until the first line is written so empty categories
/// never leave behind 0-byte placeholder files.
final class LCTextLineWriter {
    private let url: URL
    private var handle: FileHandle?
    private var buffer: Data
    private let flushThreshold: Int

    init(url: URL, flushThreshold: Int = 65_536) {
        self.url = url
        self.handle = nil
        self.flushThreshold = flushThreshold
        self.buffer = Data()
        self.buffer.reserveCapacity(min(flushThreshold, 8_192))
    }

    deinit {
        if let handle {
            if !buffer.isEmpty {
                try? handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: false)
            }
            try? handle.close()
        }
    }

    private func ensureOpen() throws -> FileHandle {
        if let handle {
            return handle
        }
        let fm = FileManager.default
        let parentDir = url.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        guard fm.createFile(atPath: url.path, contents: nil, attributes: nil) else {
            throw LCDumpStoreError.ioFailed("Unable to create '\(url.lastPathComponent)'.")
        }
        let opened = try FileHandle(forWritingTo: url)
        self.handle = opened
        return opened
    }

    func writeLine(_ line: String) throws {
        _ = try ensureOpen()
        buffer.append(contentsOf: line.utf8)
        buffer.append(0x0A)
        if buffer.count >= flushThreshold {
            try flush()
        }
    }

    func writeLineData(_ utf8Line: Data) throws {
        _ = try ensureOpen()
        buffer.append(utf8Line)
        buffer.append(0x0A)
        if buffer.count >= flushThreshold {
            try flush()
        }
    }

    func flush() throws {
        guard !buffer.isEmpty, let handle else { return }
        try handle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func finish() throws {
        guard let handle else { return }
        defer {
            try? handle.close()
            self.handle = nil
        }
        try flush()
    }
}

/// Memory-bounded streaming JSON Lines (`.jsonl`) writer backed by `FileHandle`.
final class LCJSONLineWriter {
    private let lineWriter: LCTextLineWriter
    private let encoder: JSONEncoder

    init(url: URL) {
        self.lineWriter = LCTextLineWriter(url: url)
        self.encoder = LCDumpJSON.makeCompactEncoder()
    }

    func write<T: Encodable>(_ value: T) throws {
        let data = try encoder.encode(value)
        try lineWriter.writeLineData(data)
    }

    func finish() throws {
        try lineWriter.finish()
    }
}
