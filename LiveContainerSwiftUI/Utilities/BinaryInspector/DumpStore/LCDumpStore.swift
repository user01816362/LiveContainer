//
//  LCDumpStore.swift
//  LiveContainerSwiftUI
//
//  On-device persistent Binary Inspector dump store. Streams Mach-O metadata,
//  Objective-C headers (with IMP addresses & Umbrella.h), Swift nominal types,
//  conformances, associated types, function starts, exports/symtab JSONL,
//  categorized strings, SQLite3 FTS5 search index, user research notes,
//  structural version diffs, cache pruning, retention, and streaming ZIP export.
//

import Foundation
import Observation

/// Bounded text page returned by ``LCDumpStore/readRelativeTextPage(dumpId:relativePath:maxLines:startLine:)``
/// with exact pagination state across both line-count and byte-size limits.
struct LCDumpTextPage: Sendable {
    let text: String
    let lineCount: Int
    let nextStartLine: Int
    let hasMore: Bool
    let hitByteLimit: Bool
}

/// Serializes all `_index.json` disk mutations and tracks active staging directories
/// so concurrent deletes, notes saves, cache prunes, diffs, and dumps never clobber
/// `_index.json` or delete an in-flight `.staging-*` workspace.
actor LCDumpIndexCoordinator {
    private var activeStagingNames: Set<String> = []

    func registerStaging(_ name: String) {
        activeStagingNames.insert(name)
    }

    func unregisterStaging(_ name: String) {
        activeStagingNames.remove(name)
    }

    func runSerialized<T: Sendable>(
        _ operation: @Sendable (Set<String>) throws -> T
    ) throws -> T {
        try operation(activeStagingNames)
    }
}

@MainActor
@Observable
final class LCDumpStore {
    static let shared = LCDumpStore()

    private(set) var entries: [LCDumpIndexEntry] = []
    private(set) var activeProgress: LCDumpProgress?
    private(set) var isDumping = false
    var lastError: String?

    private let indexCoordinator = LCDumpIndexCoordinator()
    private var activeDumpTask: Task<(LCDumpManifest, [LCDumpIndexEntry]), Error>?

    init() {}

    func cancelActiveDump() {
        activeDumpTask?.cancel()
    }

    // MARK: - Index & Directory Access

    func reloadIndex() async {
        let baseDir = LCPath.dumpsPath
        let shouldSweepStaging = !isDumping
        let coordinator = indexCoordinator
        let loaded: [LCDumpIndexEntry] = await Task.detached(priority: .utility) { () async -> [LCDumpIndexEntry] in
            let entries: [LCDumpIndexEntry]? = try? await coordinator.runSerialized { activeStaging -> [LCDumpIndexEntry] in
                if shouldSweepStaging {
                    _ = Self.sweepOrphanedStagingDirectories(in: baseDir, excluding: activeStaging)
                }
                return Self.loadOrRebuildIndex(baseDir: baseDir)
            }
            return entries ?? []
        }.value
        self.entries = loaded
    }

    func dumpDirectoryURL(for dumpId: String) -> URL {
        let safeId = Self.sanitizedPathComponent(dumpId, fallback: "invalid")
        return LCPath.dumpsPath.appendingPathComponent(safeId, isDirectory: true)
    }

    func loadManifest(dumpId: String) async throws -> LCDumpManifest {
        let baseDir = LCPath.dumpsPath
        return try await Task.detached(priority: .userInitiated) {
            let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: true)
            return try Self.readManifestSync(at: dumpDir)
        }.value
    }

    func loadSummaryMarkdown(dumpId: String) async throws -> String {
        let baseDir = LCPath.dumpsPath
        return try await Task.detached(priority: .userInitiated) {
            let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: true)
            let summaryURL = dumpDir.appendingPathComponent("SUMMARY.md")
            guard FileManager.default.fileExists(atPath: summaryURL.path) else {
                throw LCDumpStoreError.fileNotFound("SUMMARY.md")
            }
            return try String(contentsOf: summaryURL, encoding: .utf8)
        }.value
    }

    // MARK: - Dump Creation Pipeline

    func createDump(
        sourceURL: URL,
        displayName: String,
        bundleIdentifier: String? = nil,
        profile: LCDumpProfile,
        rootURL: URL? = nil,
        needsSecurityScope: Bool = false,
        preservingNotesFrom oldDumpId: String? = nil
    ) async throws -> LCDumpManifest {
        guard !isDumping else {
            throw LCDumpStoreError.dumpAlreadyInProgress
        }

        isDumping = true
        lastError = nil
        activeProgress = LCDumpProgress(
            phase: "Discovering targets…",
            completedTargets: 0,
            totalTargets: 1,
            currentTargetName: displayName,
            fraction: 0.02
        )

        defer {
            activeDumpTask = nil
            isDumping = false
            activeProgress = nil
        }

        let baseDir = LCPath.dumpsPath
        let docRoot = LCPath.docPath
        let groupDocRoot = LCPath.lcGroupDocPath
        let moduleRoot = LCPath.modulePath
        let groupModuleRoot = LCPath.lcGroupModulePath
        let coordinator = indexCoordinator
        let progressCallback: @Sendable (LCDumpProgress) -> Void = { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, self.isDumping else { return }
                self.activeProgress = progress
            }
        }

        do {
            let task = Task.detached(priority: .userInitiated) {
                try await Self.performCreateDump(
                    sourceURL: sourceURL,
                    displayName: displayName,
                    bundleIdentifier: bundleIdentifier,
                    profile: profile,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope,
                    preservingNotesFrom: oldDumpId,
                    baseDir: baseDir,
                    docRoot: docRoot,
                    groupDocRoot: groupDocRoot,
                    moduleRoot: moduleRoot,
                    groupModuleRoot: groupModuleRoot,
                    indexCoordinator: coordinator,
                    onProgress: progressCallback
                )
            }
            activeDumpTask = task

            let (manifest, updatedEntries) = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }

            self.entries = updatedEntries
            return manifest
        } catch {
            if !(error is CancellationError) {
                self.lastError = error.localizedDescription
            }
            throw error
        }
    }

    // MARK: - Deletion, Pruning & Retention

    func deleteDump(dumpId: String) async throws {
        let baseDir = LCPath.dumpsPath
        let coordinator = indexCoordinator
        let updatedEntries = try await Task.detached(priority: .utility) {
            try await coordinator.runSerialized { _ in
                let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: false)
                let fm = FileManager.default
                if fm.fileExists(atPath: dumpDir.path) {
                    try fm.removeItem(at: dumpDir)
                }
                return Self.rebuildAndSaveIndex(baseDir: baseDir)
            }
        }.value
        self.entries = updatedEntries
    }

    func pruneCaches() async throws -> Int64 {
        let baseDir = LCPath.dumpsPath
        let shouldSweepStaging = !isDumping
        let coordinator = indexCoordinator
        let (freedBytes, updatedEntries) = try await Task.detached(priority: .utility) {
            try await coordinator.runSerialized { activeStaging in
                var stagingFreed: Int64 = 0
                if shouldSweepStaging {
                    stagingFreed = Self.sweepOrphanedStagingDirectories(in: baseDir, excluding: activeStaging)
                }
                let (cacheFreed, entries) = try Self.performPruneCaches(baseDir: baseDir)
                return (stagingFreed + cacheFreed, entries)
            }
        }.value
        self.entries = updatedEntries
        return freedBytes
    }

    func keepOnlyLatestPerBundle() async throws -> Int {
        let baseDir = LCPath.dumpsPath
        let coordinator = indexCoordinator
        let (deletedCount, updatedEntries) = try await Task.detached(priority: .utility) {
            try await coordinator.runSerialized { _ in
                let all = Self.loadOrRebuildIndex(baseDir: baseDir)
                var grouped: [String: [LCDumpIndexEntry]] = [:]
                for entry in all {
                    let key = entry.bundleIdentifier.isEmpty
                        ? entry.displayName.lowercased()
                        : entry.bundleIdentifier.lowercased()
                    grouped[key, default: []].append(entry)
                }

                let fm = FileManager.default
                var deleted = 0
                for groupEntries in grouped.values {
                    let sorted = groupEntries.sorted {
                        if $0.createdAt != $1.createdAt {
                            return $0.createdAt > $1.createdAt
                        }
                        return $0.dumpId > $1.dumpId
                    }
                    guard sorted.count > 1 else { continue }
                    for stale in sorted.dropFirst() {
                        try Task.checkCancellation()
                        if let dir = try? Self.validatedDumpDirectory(for: stale.dumpId, baseDir: baseDir, mustExist: true) {
                            try fm.removeItem(at: dir)
                            deleted += 1
                        }
                    }
                }

                let refreshed = Self.rebuildAndSaveIndex(baseDir: baseDir)
                return (deleted, refreshed)
            }
        }.value

        self.entries = updatedEntries
        return deletedCount
    }

    func deleteDumpsOlderThan(days: Int) async throws -> Int {
        let baseDir = LCPath.dumpsPath
        let cutoff = Date().addingTimeInterval(-Double(max(0, days)) * 86_400)
        let coordinator = indexCoordinator
        let (deletedCount, updatedEntries) = try await Task.detached(priority: .utility) {
            try await coordinator.runSerialized { _ in
                let all = Self.loadOrRebuildIndex(baseDir: baseDir)
                let fm = FileManager.default
                var deleted = 0
                for entry in all where entry.createdAt < cutoff {
                    try Task.checkCancellation()
                    if let dir = try? Self.validatedDumpDirectory(for: entry.dumpId, baseDir: baseDir, mustExist: true) {
                        try fm.removeItem(at: dir)
                        deleted += 1
                    }
                }
                let refreshed = Self.rebuildAndSaveIndex(baseDir: baseDir)
                return (deleted, refreshed)
            }
        }.value

        self.entries = updatedEntries
        return deletedCount
    }

    // MARK: - Export

    func exportDumpZip(dumpId: String, excludeCaches: Bool = true) async throws -> URL {
        let baseDir = LCPath.dumpsPath
        return try await Task.detached(priority: .userInitiated) {
            let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: true)
            let safeName = Self.sanitizedPathComponent(dumpId, fallback: "Dump")
            let suffix = excludeCaches ? "" : "-full"
            let destURL = try lcExportArtifactFileURL(fileName: "\(safeName)\(suffix).zip")

            var mapping: [String: Any] = [
                "sourcePath": dumpDir.path,
                "archivePrefix": safeName,
                "skipSymlinks": true
            ]
            if excludeCaches {
                mapping["excludedNames"] = Array(LCDumpSearchIndex.prunableCacheFileNames).sorted()
            }

            if let errorMsg = LCCreateZipArchive(destURL.path, [mapping]) {
                throw LCDumpStoreError.exportFailed(errorMsg)
            }
            guard FileManager.default.fileExists(atPath: destURL.path) else {
                throw LCDumpStoreError.exportFailed("ZIP archive was not produced.")
            }
            return destURL
        }.value
    }

    // MARK: - Search, Headers, File Reading & Notes

    func searchDump(
        dumpId: String,
        query: String,
        scope: LCDumpSearchScope = .all,
        targetSlug: String? = nil,
        limit: Int = 50,
        offset: Int = 0
    ) async throws -> [LCDumpSearchHit] {
        let baseDir = LCPath.dumpsPath
        return try await Task.detached(priority: .userInitiated) {
            let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: true)
            if let slug = targetSlug, !slug.isEmpty {
                try Self.validateSingleComponent(slug)
            }
            return try LCDumpSearchIndex.search(
                dumpDirectoryURL: dumpDir,
                query: query,
                scope: scope,
                targetSlug: targetSlug,
                limit: limit,
                offset: offset
            )
        }.value
    }

    func listHeaders(dumpId: String, targetSlug: String) async throws -> [LCDumpHeaderListItem] {
        let baseDir = LCPath.dumpsPath
        return try await Task.detached(priority: .userInitiated) {
            let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: true)
            try Self.validateSingleComponent(targetSlug)

            let targetDir = dumpDir
                .appendingPathComponent("targets", isDirectory: true)
                .appendingPathComponent(targetSlug, isDirectory: true)
            let decoder = LCDumpJSON.makeDecoder()
            var items: [LCDumpHeaderListItem] = []

            let objcIndexURL = targetDir.appendingPathComponent("objc/_index.json")
            if let data = try? Data(contentsOf: objcIndexURL),
               let objcEntries = try? decoder.decode([LCDumpStoredObjCIndexEntry].self, from: data) {
                items.reserveCapacity(objcEntries.count)
                for entry in objcEntries {
                    guard let relPath = entry.relativePath, !relPath.isEmpty else { continue }
                    items.append(LCDumpHeaderListItem(
                        name: entry.name,
                        subtitle: entry.subtitle,
                        kind: entry.kind,
                        vmAddress: entry.vmAddress,
                        relativePath: relPath
                    ))
                }
            }

            let swiftIndexURL = targetDir.appendingPathComponent("swift/_index.json")
            if let data = try? Data(contentsOf: swiftIndexURL),
               let swiftEntries = try? decoder.decode([LCDumpStoredSwiftIndexEntry].self, from: data) {
                for entry in swiftEntries {
                    guard let relPath = entry.relativePath, !relPath.isEmpty else { continue }
                    items.append(LCDumpHeaderListItem(
                        name: entry.name,
                        subtitle: entry.subtitle,
                        kind: "swift",
                        vmAddress: entry.vmAddress,
                        relativePath: relPath
                    ))
                }
            }

            return items.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }.value
    }

    func readRelativeTextFile(
        dumpId: String,
        relativePath: String,
        maxLines: Int = 400,
        startLine: Int = 1
    ) async throws -> String {
        let page = try await readRelativeTextPage(
            dumpId: dumpId,
            relativePath: relativePath,
            maxLines: maxLines,
            startLine: startLine
        )
        return page.text
    }

    func readRelativeTextPage(
        dumpId: String,
        relativePath: String,
        maxLines: Int = 400,
        startLine: Int = 1
    ) async throws -> LCDumpTextPage {
        let baseDir = LCPath.dumpsPath
        return try await Task.detached(priority: .userInitiated) {
            let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: true)
            let fileURL = try Self.resolveSafeRelativeFileURL(relativePath: relativePath, inside: dumpDir)
            return try Self.readTextPage(
                at: fileURL,
                startLine: max(1, startLine),
                maxLines: max(1, maxLines)
            )
        }.value
    }

    func copyRelativeFileForSharing(
        dumpId: String,
        relativePath: String,
        suggestedName: String
    ) async throws -> URL {
        let baseDir = LCPath.dumpsPath
        return try await Task.detached(priority: .userInitiated) {
            let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: true)
            let safeSourceURL = try Self.resolveSafeRelativeFileURL(relativePath: relativePath, inside: dumpDir)
            let safeDest = try lcExportArtifactFileURL(fileName: suggestedName)
            let fm = FileManager.default
            if fm.fileExists(atPath: safeDest.path) {
                try? fm.removeItem(at: safeDest)
            }
            try fm.copyItem(at: safeSourceURL, to: safeDest)
            return safeDest
        }.value
    }

    func readNote(dumpId: String, fileName: String = "findings.md") async throws -> String {
        let baseDir = LCPath.dumpsPath
        return try await Task.detached(priority: .userInitiated) {
            let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: true)
            try Self.validateSingleComponent(fileName)
            let noteURL = dumpDir
                .appendingPathComponent("notes", isDirectory: true)
                .appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: noteURL.path) else {
                return ""
            }
            let safeURL = try Self.resolveSafeRelativeFileURL(relativePath: "notes/\(fileName)", inside: dumpDir)
            return try String(contentsOf: safeURL, encoding: .utf8)
        }.value
    }

    func saveNote(
        dumpId: String,
        fileName: String = "findings.md",
        content: String,
        append: Bool = false
    ) async throws {
        let baseDir = LCPath.dumpsPath
        let coordinator = indexCoordinator
        let updatedEntries = try await Task.detached(priority: .utility) {
            try await coordinator.runSerialized { _ in
                let dumpDir = try Self.validatedDumpDirectory(for: dumpId, baseDir: baseDir, mustExist: true)
                try Self.validateSingleComponent(fileName)

                let fm = FileManager.default
                let notesDir = dumpDir.appendingPathComponent("notes", isDirectory: true)
                try fm.createDirectory(at: notesDir, withIntermediateDirectories: true)

                let noteURL = notesDir.appendingPathComponent(fileName)
                // Verify parent stays strictly inside dumpDir (guards against symlinked `notes/`)
                let canonicalRoot = dumpDir.resolvingSymlinksInPath().standardizedFileURL.path
                let canonicalNotesDir = notesDir.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
                guard canonicalNotesDir.hasPrefix(rootPrefix) else {
                    throw LCDumpStoreError.invalidRelativePath("notes/\(fileName)")
                }

                if fm.fileExists(atPath: noteURL.path) {
                    let values = try noteURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                    guard values.isSymbolicLink != true, values.isRegularFile == true else {
                        throw LCDumpStoreError.invalidRelativePath("notes/\(fileName)")
                    }
                }

                let finalContent: String
                if append, fm.fileExists(atPath: noteURL.path),
                   let existing = try? String(contentsOf: noteURL, encoding: .utf8),
                   !existing.isEmpty {
                    let separator = existing.hasSuffix("\n") ? "\n" : "\n\n"
                    finalContent = existing + separator + content
                } else {
                    finalContent = content
                }

                try finalContent.write(to: noteURL, atomically: true, encoding: .utf8)

                // Refresh manifest notes list & storage stats
                if let manifest = try? Self.readManifestSync(at: dumpDir) {
                    let noteFiles = Self.listNoteFileNames(in: notesDir)
                    let stats = Self.calculateDirectoryStats(at: dumpDir)
                    let updatedManifest = manifest.updating(
                        updatedAt: LCDumpJSON.now(),
                        storage: stats,
                        notes: noteFiles
                    )
                    try Self.writeJSON(updatedManifest, to: dumpDir.appendingPathComponent("manifest.json"))
                }

                return Self.rebuildAndSaveIndex(baseDir: baseDir)
            }
        }.value

        self.entries = updatedEntries
    }

    // MARK: - Structural Diff

    func diffDumps(oldDumpId: String, newDumpId: String) async throws -> LCDumpDiffSummary {
        guard oldDumpId != newDumpId else {
            throw LCDumpStoreError.ioFailed("Cannot compare a dump with itself. Select two different snapshots.")
        }
        let baseDir = LCPath.dumpsPath
        let coordinator = indexCoordinator
        let (summary, updatedEntries) = try await Task.detached(priority: .userInitiated) {
            try await Self.performDiffDumps(
                oldDumpId: oldDumpId,
                newDumpId: newDumpId,
                baseDir: baseDir,
                indexCoordinator: coordinator
            )
        }.value
        self.entries = updatedEntries
        return summary
    }
}

