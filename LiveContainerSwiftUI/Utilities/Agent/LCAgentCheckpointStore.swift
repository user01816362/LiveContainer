//
//  LCAgentCheckpointStore.swift
//  LiveContainerSwiftUI
//
//  APFS copy-on-write (clonefile) project checkpoint store with atomic swap
//  restore, automatic 20-snapshot retention pruning, and unified line diffing.
//

import Darwin
import Foundation

enum LCAgentCheckpointError: LocalizedError, Sendable {
    case invalidIdentifier(String)
    case projectDirectoryMissing(String)
    case snapshotNotFound(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidIdentifier(let id):
            return "Invalid checkpoint identifier: '\(id)'."
        case .projectDirectoryMissing(let path):
            return "Project directory does not exist: \(path)"
        case .snapshotNotFound(let name):
            return "Checkpoint snapshot '\(name)' could not be found on disk."
        case .ioFailed(let detail):
            return "Checkpoint operation failed: \(detail)"
        }
    }
}

enum LCAgentCheckpointStore {
    static let maxCheckpointsPerProject = 20

    private static var checkpointsRootURL: URL {
        LCPath.agentDataPath.appendingPathComponent("checkpoints", isDirectory: true)
    }

    // MARK: - Public API

    static func createCheckpoint(
        projectId: String,
        projectDir: URL,
        label: String
    ) throws -> LCAgentCheckpoint {
        try createCheckpointInternal(
            projectId: projectId,
            projectDir: projectDir,
            label: label,
            protectedSnapshotFolderName: nil
        )
    }

    static func listCheckpoints(projectId: String) -> [LCAgentCheckpoint] {
        guard let projectCheckpointsDir = try? validatedProjectCheckpointsDirectory(projectId: projectId) else {
            return []
        }
        let fm = FileManager.default
        let loaded = loadIndex(at: projectCheckpointsDir)
        let valid = loaded.filter { checkpoint in
            guard isSafeSinglePathComponent(checkpoint.snapshotFolderName) else { return false }
            let folderURL = projectCheckpointsDir.appendingPathComponent(checkpoint.snapshotFolderName, isDirectory: true)
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: folderURL.path, isDirectory: &isDir) && isDir.boolValue
        }
        return valid
    }

    static func restoreCheckpoint(
        _ checkpoint: LCAgentCheckpoint,
        to projectDir: URL
    ) throws {
        let projectCheckpointsDir = try validatedProjectCheckpointsDirectory(projectId: checkpoint.projectId)
        guard isSafeSinglePathComponent(checkpoint.snapshotFolderName) else {
            throw LCAgentCheckpointError.invalidIdentifier(checkpoint.snapshotFolderName)
        }

        let snapshotURL = projectCheckpointsDir.appendingPathComponent(
            checkpoint.snapshotFolderName,
            isDirectory: true
        )
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: snapshotURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCAgentCheckpointError.snapshotNotFound(checkpoint.snapshotFolderName)
        }

        // Verify the snapshot path resolves strictly inside this project's checkpoints folder.
        let canonicalRoot = projectCheckpointsDir.resolvingSymlinksInPath().standardizedFileURL.path
        let canonicalSnapshot = snapshotURL.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        guard canonicalSnapshot.hasPrefix(rootPrefix) else {
            throw LCAgentCheckpointError.invalidIdentifier(checkpoint.snapshotFolderName)
        }

        // Create a safety checkpoint of the current project state first while ensuring the
        // target snapshot cannot be evicted during retention pruning.
        var existingProjectIsDir: ObjCBool = false
        if fm.fileExists(atPath: projectDir.path, isDirectory: &existingProjectIsDir),
           existingProjectIsDir.boolValue {
            _ = try createCheckpointInternal(
                projectId: checkpoint.projectId,
                projectDir: projectDir,
                label: "Before Restore",
                protectedSnapshotFolderName: checkpoint.snapshotFolderName
            )
        }

        let parentDir = projectDir.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let token = UUID().uuidString
        let stagedRestoreURL = parentDir.appendingPathComponent(".lc-restore-stage-\(token)", isDirectory: true)
        let backupOldURL = parentDir.appendingPathComponent(".lc-restore-backup-\(token)", isDirectory: true)

        var stagedCreated = false
        defer {
            if stagedCreated && fm.fileExists(atPath: stagedRestoreURL.path) {
                try? fm.removeItem(at: stagedRestoreURL)
            }
        }

        try cloneOrCopyDirectory(from: snapshotURL, to: stagedRestoreURL)
        stagedCreated = true

        var movedOriginalToBackup = false
        if fm.fileExists(atPath: projectDir.path) {
            do {
                try fm.moveItem(at: projectDir, to: backupOldURL)
                movedOriginalToBackup = true
            } catch {
                throw LCAgentCheckpointError.ioFailed("Failed to prepare current project directory for swap: \(error.localizedDescription)")
            }
        }

        do {
            try fm.moveItem(at: stagedRestoreURL, to: projectDir)
            stagedCreated = false
        } catch {
            if movedOriginalToBackup && fm.fileExists(atPath: backupOldURL.path) {
                try? fm.moveItem(at: backupOldURL, to: projectDir)
            }
            throw LCAgentCheckpointError.ioFailed("Failed to move restored snapshot into place: \(error.localizedDescription)")
        }

        if movedOriginalToBackup && fm.fileExists(atPath: backupOldURL.path) {
            try? fm.removeItem(at: backupOldURL)
        }
    }

    static func computeUnifiedDiff(
        oldText: String,
        newText: String,
        filePath: String,
        maxPreviewLines: Int = 80
    ) -> LCAgentFileChangeSummary {
        let clampedMaxLines = max(1, maxPreviewLines)
        if oldText == newText {
            return LCAgentFileChangeSummary(
                filePath: filePath,
                addedLines: 0,
                removedLines: 0,
                diffPreview: ""
            )
        }

        let oldLines = splitLinesForDiff(oldText)
        let newLines = splitLinesForDiff(newText)

        // Trim common prefix and suffix in O(N) before running Myers diff on the changed core.
        var prefixCount = 0
        let minCount = min(oldLines.count, newLines.count)
        while prefixCount < minCount && oldLines[prefixCount] == newLines[prefixCount] {
            prefixCount += 1
        }

        var suffixCount = 0
        while suffixCount < (minCount - prefixCount)
            && oldLines[oldLines.count - 1 - suffixCount] == newLines[newLines.count - 1 - suffixCount] {
            suffixCount += 1
        }

        let oldMid = Array(oldLines[prefixCount..<(oldLines.count - suffixCount)])
        let newMid = Array(newLines[prefixCount..<(newLines.count - suffixCount)])

        let editOps = buildEditOperations(
            oldLines: oldLines,
            newLines: newLines,
            prefixCount: prefixCount,
            suffixCount: suffixCount,
            oldMid: oldMid,
            newMid: newMid
        )

        var addedLines = 0
        var removedLines = 0
        for op in editOps {
            switch op {
            case .insert:
                addedLines += 1
            case .delete:
                removedLines += 1
            case .equal:
                break
            }
        }

        let preview = renderUnifiedHunks(
            ops: editOps,
            contextLines: 2,
            maxPreviewLines: clampedMaxLines
        )

        return LCAgentFileChangeSummary(
            filePath: filePath,
            addedLines: addedLines,
            removedLines: removedLines,
            diffPreview: preview
        )
    }

    // MARK: - Internal Snapshot Storage

    private static func createCheckpointInternal(
        projectId: String,
        projectDir: URL,
        label: String,
        protectedSnapshotFolderName: String?
    ) throws -> LCAgentCheckpoint {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: projectDir.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCAgentCheckpointError.projectDirectoryMissing(projectDir.path)
        }

        let projectCheckpointsDir = try validatedProjectCheckpointsDirectory(projectId: projectId)
        try fm.createDirectory(at: projectCheckpointsDir, withIntermediateDirectories: true)

        let checkpointId = UUID()
        let now = Date()
        let stamp = Int(now.timeIntervalSince1970)
        let shortId = String(checkpointId.uuidString.prefix(8)).lowercased()
        let snapshotFolderName = "cp-\(stamp)-\(shortId)"

        let stagingURL = projectCheckpointsDir.appendingPathComponent(".staging-\(checkpointId.uuidString)", isDirectory: true)
        let snapshotURL = projectCheckpointsDir.appendingPathComponent(snapshotFolderName, isDirectory: true)

        var committed = false
        defer {
            if !committed && fm.fileExists(atPath: stagingURL.path) {
                try? fm.removeItem(at: stagingURL)
            }
        }

        try cloneOrCopyDirectory(from: projectDir, to: stagingURL)
        let fileCount = countRegularFiles(in: stagingURL)

        if fm.fileExists(atPath: snapshotURL.path) {
            try fm.removeItem(at: snapshotURL)
        }
        try fm.moveItem(at: stagingURL, to: snapshotURL)
        committed = true

        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let checkpoint = LCAgentCheckpoint(
            id: checkpointId,
            label: trimmedLabel.isEmpty ? "Checkpoint" : trimmedLabel,
            projectId: projectId,
            createdAt: now,
            snapshotFolderName: snapshotFolderName,
            fileCount: fileCount
        )

        var existing = loadIndex(at: projectCheckpointsDir)
        existing.removeAll { $0.snapshotFolderName == snapshotFolderName }
        existing.insert(checkpoint, at: 0)

        // Prune oldest snapshots beyond the per-project cap.
        if existing.count > maxCheckpointsPerProject {
            var kept: [LCAgentCheckpoint] = []
            var evicted: [LCAgentCheckpoint] = []
            for entry in existing {
                if kept.count < maxCheckpointsPerProject {
                    kept.append(entry)
                } else if let protectedSnapshotFolderName,
                          entry.snapshotFolderName == protectedSnapshotFolderName {
                    if let lastNonProtectedIdx = kept.lastIndex(where: {
                        $0.snapshotFolderName != snapshotFolderName && $0.snapshotFolderName != protectedSnapshotFolderName
                    }) {
                        evicted.append(kept.remove(at: lastNonProtectedIdx))
                        kept.append(entry)
                    } else {
                        kept.append(entry)
                    }
                } else {
                    evicted.append(entry)
                }
            }
            existing = kept
            for stale in evicted where isSafeSinglePathComponent(stale.snapshotFolderName) {
                let staleURL = projectCheckpointsDir.appendingPathComponent(stale.snapshotFolderName, isDirectory: true)
                try? fm.removeItem(at: staleURL)
            }
        }

        try saveIndex(existing, to: projectCheckpointsDir)
        return checkpoint
    }

    private static func cloneOrCopyDirectory(from sourceURL: URL, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }

        let cloneResult: Int32 = sourceURL.withUnsafeFileSystemRepresentation { srcPtr in
            destinationURL.withUnsafeFileSystemRepresentation { dstPtr in
                guard let srcPtr, let dstPtr else {
                    errno = EINVAL
                    return -1
                }
                return clonefile(srcPtr, dstPtr, UInt32(CLONE_NOFOLLOW))
            }
        }

        if cloneResult == 0 {
            return
        }

        // APFS clonefile can return EXDEV, ENOTSUP, ENOTTY, etc. — clean up any partial target and fall back.
        if fm.fileExists(atPath: destinationURL.path) {
            try? fm.removeItem(at: destinationURL)
        }
        do {
            try fm.copyItem(at: sourceURL, to: destinationURL)
        } catch {
            throw LCAgentCheckpointError.ioFailed("Failed to snapshot directory '\(sourceURL.lastPathComponent)': \(error.localizedDescription)")
        }
    }

    private static func countRegularFiles(in directoryURL: URL) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return 0
        }
        var count = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
               values.isRegularFile == true,
               values.isSymbolicLink != true {
                count += 1
            }
        }
        return count
    }

    private static func validatedProjectCheckpointsDirectory(projectId: String) throws -> URL {
        guard isSafeSinglePathComponent(projectId) else {
            throw LCAgentCheckpointError.invalidIdentifier(projectId)
        }
        let dir = checkpointsRootURL.appendingPathComponent(projectId, isDirectory: true)
        let rootPath = checkpointsRootURL.standardizedFileURL.path
        let dirPath = dir.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard dirPath.hasPrefix(prefix) else {
            throw LCAgentCheckpointError.invalidIdentifier(projectId)
        }
        return dir
    }

    private static func isSafeSinglePathComponent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == value,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            return false
        }
        return true
    }

    private static func loadIndex(at projectCheckpointsDir: URL) -> [LCAgentCheckpoint] {
        let indexURL = projectCheckpointsDir.appendingPathComponent("index.json")
        guard let data = try? Data(contentsOf: indexURL) else {
            return []
        }
        let fractionalDecoder = JSONDecoder()
        fractionalDecoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let str = try container.decode(String.self)
            if let date = try? Date(str, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return date
            }
            if let date = try? Date(str, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false)) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(str)")
        }
        if let decoded = try? fractionalDecoder.decode([LCAgentCheckpoint].self, from: data) {
            return decoded
        }
        let fallbackDecoder = JSONDecoder()
        return (try? fallbackDecoder.decode([LCAgentCheckpoint].self, from: data)) ?? []
    }

    private static func saveIndex(_ checkpoints: [LCAgentCheckpoint], to projectCheckpointsDir: URL) throws {
        let indexURL = projectCheckpointsDir.appendingPathComponent("index.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        let data = try encoder.encode(checkpoints)
        try data.write(to: indexURL, options: .atomic)
    }

    // MARK: - Unified Line Diff Engine

    private enum DiffOp {
        case equal(oldLine: Int, newLine: Int, text: String)
        case delete(oldLine: Int, text: String)
        case insert(newLine: Int, text: String)

        var isChange: Bool {
            switch self {
            case .equal: return false
            case .delete, .insert: return true
            }
        }
    }

    private static func splitLinesForDiff(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if normalized.hasSuffix("\n"), let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        return lines
    }

    private static func buildEditOperations(
        oldLines: [String],
        newLines: [String],
        prefixCount: Int,
        suffixCount: Int,
        oldMid: [String],
        newMid: [String]
    ) -> [DiffOp] {
        var ops: [DiffOp] = []
        ops.reserveCapacity(max(oldLines.count, newLines.count) + 16)

        for idx in 0..<prefixCount {
            ops.append(.equal(oldLine: idx + 1, newLine: idx + 1, text: oldLines[idx]))
        }

        // Use Swift stdlib's Myers diff for normal-sized middle sections; fall back to
        // O(N) block replacement for massive divergent files to guarantee fast execution.
        if oldMid.count + newMid.count <= 4000 {
            let diff = newMid.difference(from: oldMid)
            var removedOffsets = Set<Int>()
            var insertedOffsets = Set<Int>()
            for change in diff {
                switch change {
                case .remove(let offset, _, _):
                    removedOffsets.insert(offset)
                case .insert(let offset, _, _):
                    insertedOffsets.insert(offset)
                }
            }

            var oldIdx = 0
            var newIdx = 0
            while oldIdx < oldMid.count || newIdx < newMid.count {
                if oldIdx < oldMid.count && removedOffsets.contains(oldIdx) {
                    ops.append(.delete(oldLine: prefixCount + oldIdx + 1, text: oldMid[oldIdx]))
                    oldIdx += 1
                } else if newIdx < newMid.count && insertedOffsets.contains(newIdx) {
                    ops.append(.insert(newLine: prefixCount + newIdx + 1, text: newMid[newIdx]))
                    newIdx += 1
                } else if oldIdx < oldMid.count && newIdx < newMid.count {
                    ops.append(.equal(
                        oldLine: prefixCount + oldIdx + 1,
                        newLine: prefixCount + newIdx + 1,
                        text: oldMid[oldIdx]
                    ))
                    oldIdx += 1
                    newIdx += 1
                } else if oldIdx < oldMid.count {
                    ops.append(.delete(oldLine: prefixCount + oldIdx + 1, text: oldMid[oldIdx]))
                    oldIdx += 1
                } else {
                    ops.append(.insert(newLine: prefixCount + newIdx + 1, text: newMid[newIdx]))
                    newIdx += 1
                }
            }
        } else {
            for (offset, line) in oldMid.enumerated() {
                ops.append(.delete(oldLine: prefixCount + offset + 1, text: line))
            }
            for (offset, line) in newMid.enumerated() {
                ops.append(.insert(newLine: prefixCount + offset + 1, text: line))
            }
        }

        let oldSuffixStart = oldLines.count - suffixCount
        let newSuffixStart = newLines.count - suffixCount
        for offset in 0..<suffixCount {
            ops.append(.equal(
                oldLine: oldSuffixStart + offset + 1,
                newLine: newSuffixStart + offset + 1,
                text: oldLines[oldSuffixStart + offset]
            ))
        }

        return ops
    }

    private static func renderUnifiedHunks(
        ops: [DiffOp],
        contextLines: Int,
        maxPreviewLines: Int
    ) -> String {
        let changeIndices = ops.indices.filter { ops[$0].isChange }
        guard !changeIndices.isEmpty else { return "" }

        // Group nearby changes into merged hunks.
        var hunkRanges: [ClosedRange<Int>] = []
        for idx in changeIndices {
            let start = max(0, idx - contextLines)
            let end = min(ops.count - 1, idx + contextLines)
            if let last = hunkRanges.last, start <= last.upperBound + 1 {
                hunkRanges[hunkRanges.count - 1] = last.lowerBound...max(last.upperBound, end)
            } else {
                hunkRanges.append(start...end)
            }
        }

        var outputLines: [String] = []
        outputLines.reserveCapacity(min(maxPreviewLines + 2, 128))
        var truncatedCount = 0

        for range in hunkRanges {
            var oldStart: Int?
            var newStart: Int?
            var oldCount = 0
            var newCount = 0

            for idx in range {
                switch ops[idx] {
                case .equal(let oldLine, let newLine, _):
                    if oldStart == nil { oldStart = oldLine }
                    if newStart == nil { newStart = newLine }
                    oldCount += 1
                    newCount += 1
                case .delete(let oldLine, _):
                    if oldStart == nil { oldStart = oldLine }
                    oldCount += 1
                case .insert(let newLine, _):
                    if newStart == nil { newStart = newLine }
                    newCount += 1
                }
            }

            let resolvedOldStart = oldStart ?? 1
            let resolvedNewStart = newStart ?? 1
            let header = "@@ -\(resolvedOldStart),\(oldCount) +\(resolvedNewStart),\(newCount) @@"

            if outputLines.count < maxPreviewLines {
                outputLines.append(header)
            } else {
                truncatedCount += 1
            }

            for idx in range {
                let renderedLine: String
                switch ops[idx] {
                case .equal(_, _, let text):
                    renderedLine = " \(text)"
                case .delete(_, let text):
                    renderedLine = "-\(text)"
                case .insert(_, let text):
                    renderedLine = "+\(text)"
                }

                if outputLines.count < maxPreviewLines {
                    outputLines.append(renderedLine)
                } else {
                    truncatedCount += 1
                }
            }
        }

        if truncatedCount > 0 {
            outputLines.append("… (\(truncatedCount) more diff line\(truncatedCount == 1 ? "" : "s") omitted)")
        }

        return outputLines.joined(separator: "\n")
    }
}
