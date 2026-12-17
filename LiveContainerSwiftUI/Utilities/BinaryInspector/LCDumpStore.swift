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

import CryptoKit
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
private actor LCDumpIndexCoordinator {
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
        let tweakRoot = LCPath.tweakPath
        let groupTweakRoot = LCPath.lcGroupTweakPath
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
                    tweakRoot: tweakRoot,
                    groupTweakRoot: groupTweakRoot,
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

// MARK: - Nonisolated Dump Engine Implementation

extension LCDumpStore {

    private struct TargetProcessingOutput: Sendable {
        let manifest: LCDumpTargetManifest
        let compatibilityIssues: Int
        let compatibilityWarnings: Int
        let highlightEntitlements: [String]
        let summaryIssues: [String]
    }

    private struct ResolvedBundleContext: Sendable {
        let displayName: String
        let bundleIdentifier: String
        let version: String
        let build: String
        let executableName: String?
        let minimumOSVersion: String?
        let urlSchemes: [String]
        let isBundleDirectory: Bool
        let infoPlistXMLData: Data?
        let mobileProvisionJSONData: Data?
        let targets: [LCMachOTargetItem]
    }

    nonisolated private static func performCreateDump(
        sourceURL: URL,
        displayName: String,
        bundleIdentifier: String?,
        profile: LCDumpProfile,
        rootURL: URL?,
        needsSecurityScope: Bool,
        preservingNotesFrom oldDumpId: String?,
        baseDir: URL,
        docRoot: URL,
        groupDocRoot: URL,
        tweakRoot: URL,
        groupTweakRoot: URL,
        indexCoordinator: LCDumpIndexCoordinator,
        onProgress: @Sendable (LCDumpProgress) -> Void
    ) async throws -> (LCDumpManifest, [LCDumpIndexEntry]) {
        let fm = FileManager.default
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)

        try Task.checkCancellation()

        // Always fall back to `sourceURL` for security-scoped access when `rootURL == nil`
        // so embedded Mach-O targets inside a security-scoped `.app` bundle inherit access.
        let effectiveScopeRoot = rootURL ?? sourceURL

        // 1. Inspect source bundle / binary and discover targets
        let resolved = try inspectSource(
            sourceURL: sourceURL,
            displayName: displayName,
            bundleIdentifier: bundleIdentifier,
            profile: profile,
            rootURL: effectiveScopeRoot,
            needsSecurityScope: needsSecurityScope
        )

        guard !resolved.targets.isEmpty else {
            throw LCDumpStoreError.noInspectableTargets(displayName)
        }

        let createdAt = LCDumpJSON.now()
        let dumpId = generateUniqueDumpId(
            bundleIdentifier: resolved.bundleIdentifier,
            displayName: resolved.displayName,
            version: resolved.version,
            date: createdAt,
            baseDir: baseDir
        )

        // Stage inside baseDir so final moveItem is an atomic O(1) APFS rename on the same volume
        let stagingName = ".staging-\(UUID().uuidString)"
        let stagingDir = baseDir.appendingPathComponent(stagingName, isDirectory: true)
        await indexCoordinator.registerStaging(stagingName)
        var committed = false
        defer {
            if !committed {
                try? fm.removeItem(at: stagingDir)
            }
            Task {
                await indexCoordinator.unregisterStaging(stagingName)
            }
        }

        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        // 2. Write bundle metadata
        let bundleDir = stagingDir.appendingPathComponent("bundle", isDirectory: true)
        try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)

        let sourceRelativePath = computeSourceRelativePath(
            sourceURL: sourceURL,
            docRoot: docRoot,
            groupDocRoot: groupDocRoot,
            tweakRoot: tweakRoot,
            groupTweakRoot: groupTweakRoot,
            extraRoot: rootURL
        )

        if let infoPlistXMLData = resolved.infoPlistXMLData {
            try infoPlistXMLData.write(to: bundleDir.appendingPathComponent("Info.plist"), options: .atomic)
        }
        if let mobileProvisionJSONData = resolved.mobileProvisionJSONData {
            try mobileProvisionJSONData.write(to: bundleDir.appendingPathComponent("mobileprovision.json"), options: .atomic)
        }

        let storedBundleInfo = LCDumpStoredBundleInfo(
            displayName: resolved.displayName,
            bundleIdentifier: resolved.bundleIdentifier,
            version: resolved.version,
            build: resolved.build,
            executableName: resolved.executableName,
            minimumOSVersion: resolved.minimumOSVersion,
            sourceRelativePath: sourceRelativePath,
            isBundleDirectory: resolved.isBundleDirectory,
            hasInfoPlist: resolved.infoPlistXMLData != nil,
            hasMobileProvision: resolved.mobileProvisionJSONData != nil,
            urlSchemes: resolved.urlSchemes
        )
        try writeJSON(storedBundleInfo, to: bundleDir.appendingPathComponent("info.json"))

        // 3. Prepare SQLite3 FTS5 search index writer
        let searchDBURL = stagingDir.appendingPathComponent(LCDumpSearchIndex.databaseFileName)
        let ftsWriter = try LCDumpSearchIndex.Writer(databaseURL: searchDBURL)
        defer { ftsWriter.close() }

        // 4. Sequentially process each target inside autoreleasepool with cancellation checks
        let targetsRootDir = stagingDir.appendingPathComponent("targets", isDirectory: true)
        try fm.createDirectory(at: targetsRootDir, withIntermediateDirectories: true)

        var seenSlugs = Set<String>()
        var targetManifests: [LCDumpTargetManifest] = []
        var totalCompatIssues = 0
        var totalCompatWarnings = 0
        var encryptedTargets = 0
        var allHighlights: [String] = []
        var seenHighlights = Set<String>()
        var summaryIssueLines: [String] = []
        let totalTargets = resolved.targets.count
        let globalFTSBudget = 250_000

        for (idx, target) in resolved.targets.enumerated() {
            try Task.checkCancellation()

            let fraction = 0.05 + (Double(idx) / Double(max(totalTargets, 1))) * 0.85
            onProgress(LCDumpProgress(
                phase: "Dumping \(target.displayName) (\(idx + 1)/\(totalTargets))",
                completedTargets: idx,
                totalTargets: totalTargets,
                currentTargetName: target.displayName,
                fraction: fraction
            ))

            let slug = makeUniqueTargetSlug(for: target, seenLowercased: &seenSlugs)
            let isPrimaryTarget = (idx == 0)

            do {
                let output = try autoreleasepool {
                    try processSingleTarget(
                        target: target,
                        slug: slug,
                        isPrimaryTarget: isPrimaryTarget,
                        sourceBundleURL: resolved.isBundleDirectory ? sourceURL : nil,
                        profile: profile,
                        rootURL: effectiveScopeRoot,
                        needsSecurityScope: needsSecurityScope,
                        targetsRootDir: targetsRootDir,
                        ftsWriter: ftsWriter,
                        globalFTSBudget: globalFTSBudget
                    )
                }

                targetManifests.append(output.manifest)
                totalCompatIssues += output.compatibilityIssues
                totalCompatWarnings += output.compatibilityWarnings
                if output.manifest.isEncrypted {
                    encryptedTargets += 1
                }
                for item in output.highlightEntitlements where seenHighlights.insert(item).inserted {
                    if allHighlights.count < 16 {
                        allHighlights.append(item)
                    }
                }
                summaryIssueLines.append(contentsOf: output.summaryIssues)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // In multi-target Full Bundle dumps, skip malformed secondary binaries gracefully
                if totalTargets == 1 {
                    throw error
                }
                summaryIssueLines.append("- **[\(target.displayName)]** Skipped target due to parse error: \(error.localizedDescription)")
            }
        }

        guard !targetManifests.isEmpty else {
            throw LCDumpStoreError.noInspectableTargets(displayName)
        }

        try Task.checkCancellation()
        onProgress(LCDumpProgress(
            phase: "Finalizing index & manifest…",
            completedTargets: totalTargets,
            totalTargets: totalTargets,
            currentTargetName: resolved.displayName,
            fraction: 0.94
        ))

        // 5. Finalize SQLite FTS5 index
        try ftsWriter.finish()

        // 6. Create / preserve notes directory
        let notesDir = stagingDir.appendingPathComponent("notes", isDirectory: true)
        try setupNotesDirectory(
            notesDir: notesDir,
            displayName: resolved.displayName,
            bundleIdentifier: resolved.bundleIdentifier,
            dumpId: dumpId,
            preservingNotesFrom: oldDumpId,
            baseDir: baseDir
        )
        let noteFileNames = listNoteFileNames(in: notesDir)

        // 7. Compute totals
        let totalObjCClasses = targetManifests.reduce(0) { $0 + $1.counts.objcClasses }
        let totalObjCProtocols = targetManifests.reduce(0) { $0 + $1.counts.objcProtocols }
        let totalObjCCategories = targetManifests.reduce(0) { $0 + $1.counts.objcCategories }
        let totalSwiftTypes = targetManifests.reduce(0) { $0 + $1.counts.swiftTypes }
        let totalSymbols = targetManifests.reduce(0) { $0 + $1.counts.exports + $1.counts.symtab }
        let totalStrings = targetManifests.reduce(0) { $0 + $1.counts.strings }

        // 8. Write SUMMARY.md
        let prelimManifest = LCDumpManifest(
            schemaVersion: LCDumpManifest.currentSchemaVersion,
            dumpId: dumpId,
            createdAt: createdAt,
            updatedAt: createdAt,
            profile: profile,
            displayName: resolved.displayName,
            bundleIdentifier: resolved.bundleIdentifier,
            version: resolved.version,
            build: resolved.build,
            sourceRelativePath: sourceRelativePath,
            storage: .zero,
            targetCount: targetManifests.count,
            encryptedTargets: encryptedTargets,
            compatibilityIssues: totalCompatIssues,
            compatibilityWarnings: totalCompatWarnings,
            totalObjCClasses: totalObjCClasses,
            totalObjCProtocols: totalObjCProtocols,
            totalObjCCategories: totalObjCCategories,
            totalSwiftTypes: totalSwiftTypes,
            totalSymbols: totalSymbols,
            totalStrings: totalStrings,
            highlightEntitlements: allHighlights,
            targets: targetManifests,
            notes: noteFileNames
        )

        let summaryMD = renderDumpSummaryMarkdown(
            manifest: prelimManifest,
            bundleInfo: storedBundleInfo,
            compatibilityLines: summaryIssueLines
        )
        try summaryMD.write(
            to: stagingDir.appendingPathComponent("SUMMARY.md"),
            atomically: true,
            encoding: .utf8
        )

        // 9. Write preliminary manifest, measure exact storage stats, rewrite final manifest
        let manifestURL = stagingDir.appendingPathComponent("manifest.json")
        try writeJSON(prelimManifest, to: manifestURL)
        let finalStats = calculateDirectoryStats(at: stagingDir)
        let finalManifest = prelimManifest.updating(storage: finalStats)
        try writeJSON(finalManifest, to: manifestURL)

        // 10. Atomically swap staging directory into LCPath.dumpsPath/<dumpId> & rebuild _index.json serially
        let destinationDir = baseDir.appendingPathComponent(dumpId, isDirectory: true)
        let updatedEntries = try await indexCoordinator.runSerialized { _ in
            if FileManager.default.fileExists(atPath: destinationDir.path) {
                throw LCDumpStoreError.ioFailed("Dump destination '\(dumpId)' already exists.")
            }
            try FileManager.default.moveItem(at: stagingDir, to: destinationDir)
            return Self.rebuildAndSaveIndex(baseDir: baseDir)
        }
        committed = true

        onProgress(LCDumpProgress(
            phase: "Completed",
            completedTargets: totalTargets,
            totalTargets: totalTargets,
            currentTargetName: resolved.displayName,
            fraction: 1.0
        ))

        return (finalManifest, updatedEntries)
    }

    // MARK: - Source Discovery & Bundle Parsing

    nonisolated private static func inspectSource(
        sourceURL: URL,
        displayName: String,
        bundleIdentifier: String?,
        profile: LCDumpProfile,
        rootURL: URL?,
        needsSecurityScope: Bool
    ) throws -> ResolvedBundleContext {
        let scopeRoot = rootURL ?? sourceURL
        return try LCFileExplorerService.withSecurityScope(rootURL: scopeRoot, needsSecurityScope: needsSecurityScope) {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
                throw LCDumpStoreError.ioFailed("Source path does not exist: \(sourceURL.lastPathComponent)")
            }

            if !isDir.boolValue {
                guard LCBoundedFileReader.isMachOFile(at: sourceURL) else {
                    throw LCDumpStoreError.noInspectableTargets(displayName)
                }
                let target = LCMachOTargetItem(
                    id: "standalone:\(sourceURL.lastPathComponent)",
                    displayName: sourceURL.lastPathComponent,
                    relativePath: sourceURL.lastPathComponent,
                    executableURL: sourceURL,
                    bundleURL: nil,
                    kind: .standalone
                )
                let fallbackId = (bundleIdentifier?.isEmpty == false)
                    ? bundleIdentifier!
                    : sanitizedPathComponent(displayName, fallback: "binary")
                return ResolvedBundleContext(
                    displayName: displayName,
                    bundleIdentifier: fallbackId,
                    version: "1.0",
                    build: "",
                    executableName: sourceURL.lastPathComponent,
                    minimumOSVersion: nil,
                    urlSchemes: [],
                    isBundleDirectory: false,
                    infoPlistXMLData: nil,
                    mobileProvisionJSONData: nil,
                    targets: [target]
                )
            }

            // Directory / App Bundle
            var resolvedName = displayName
            var resolvedBundleId = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var resolvedVersion = ""
            var resolvedBuild = ""
            var execName: String?
            var minOS: String?
            var urlSchemes: [String] = []
            var infoPlistXMLData: Data?

            // Check LCAppInfo.plist for original bundle ID when LiveContainer rewrote Info.plist
            let lcAppInfoURL = sourceURL.appendingPathComponent("LCAppInfo.plist")
            if resolvedBundleId.isEmpty,
               let lcData = try? Data(contentsOf: lcAppInfoURL),
               let lcDict = try? PropertyListSerialization.propertyList(from: lcData, format: nil) as? [String: Any],
               (lcDict["doUseLCBundleId"] as? NSNumber)?.boolValue == true,
               let originalId = lcDict["LCOrignalBundleIdentifier"] as? String,
               !originalId.isEmpty {
                resolvedBundleId = originalId
            }

            let infoPlistURL = sourceURL.appendingPathComponent("Info.plist")
            if let rawInfoData = try? Data(contentsOf: infoPlistURL) {
                if let plistObj = try? PropertyListSerialization.propertyList(from: rawInfoData, format: nil) {
                    // Persist XML representation so text viewers can read Info.plist directly
                    if let xmlData = try? PropertyListSerialization.data(fromPropertyList: plistObj, format: .xml, options: 0) {
                        infoPlistXMLData = xmlData
                    } else {
                        infoPlistXMLData = rawInfoData
                    }

                    if let dict = plistObj as? [String: Any] {
                        if resolvedName.isEmpty {
                            resolvedName = (dict["CFBundleDisplayName"] as? String)
                                ?? (dict["CFBundleName"] as? String)
                                ?? sourceURL.deletingPathExtension().lastPathComponent
                        }
                        if resolvedBundleId.isEmpty {
                            resolvedBundleId = (dict["CFBundleIdentifier"] as? String) ?? ""
                        }
                        resolvedVersion = (dict["CFBundleShortVersionString"] as? String) ?? ""
                        resolvedBuild = (dict["CFBundleVersion"] as? String) ?? ""
                        execName = dict["CFBundleExecutable"] as? String
                        minOS = dict["MinimumOSVersion"] as? String

                        if let urlTypes = dict["CFBundleURLTypes"] as? [[String: Any]] {
                            var schemes = Set<String>()
                            for urlType in urlTypes {
                                if let list = urlType["CFBundleURLSchemes"] as? [String] {
                                    for s in list where !s.isEmpty {
                                        schemes.insert(s)
                                    }
                                }
                            }
                            urlSchemes = schemes.sorted()
                        }
                    }
                } else {
                    infoPlistXMLData = rawInfoData
                }
            }

            if resolvedBundleId.isEmpty {
                resolvedBundleId = sanitizedPathComponent(resolvedName, fallback: "bundle")
            }
            if resolvedVersion.isEmpty {
                resolvedVersion = resolvedBuild.isEmpty ? "unknown" : resolvedBuild
            }

            // Parse embedded.mobileprovision if present
            let mobileProvisionURL = sourceURL.appendingPathComponent("embedded.mobileprovision")
            let mobileProvisionJSONData = parseMobileProvisionToJSON(at: mobileProvisionURL)

            // Discover Mach-O targets inside bundle
            let discovered = LCMachOParser.listBundleTargets(
                bundleURL: sourceURL,
                rootURL: scopeRoot,
                needsSecurityScope: false // already inside security scope
            )

            let selectedTargets: [LCMachOTargetItem]
            switch profile {
            case .quickTriage, .standard:
                if let main = discovered.first(where: { $0.kind == .appExecutable }) ?? discovered.first {
                    selectedTargets = [main]
                } else {
                    selectedTargets = []
                }
            case .fullBundle:
                selectedTargets = discovered
            }

            return ResolvedBundleContext(
                displayName: resolvedName,
                bundleIdentifier: resolvedBundleId,
                version: resolvedVersion,
                build: resolvedBuild,
                executableName: execName,
                minimumOSVersion: minOS,
                urlSchemes: urlSchemes,
                isBundleDirectory: true,
                infoPlistXMLData: infoPlistXMLData,
                mobileProvisionJSONData: mobileProvisionJSONData,
                targets: selectedTargets
            )
        }
    }

    // MARK: - Single Target Streaming Processor

    nonisolated private static func processSingleTarget(
        target: LCMachOTargetItem,
        slug: String,
        isPrimaryTarget: Bool,
        sourceBundleURL: URL?,
        profile: LCDumpProfile,
        rootURL: URL?,
        needsSecurityScope: Bool,
        targetsRootDir: URL,
        ftsWriter: LCDumpSearchIndex.Writer,
        globalFTSBudget: Int
    ) throws -> TargetProcessingOutput {
        let fm = FileManager.default
        let targetDir = targetsRootDir.appendingPathComponent(slug, isDirectory: true)
        let machoDir = targetDir.appendingPathComponent("macho", isDirectory: true)
        try fm.createDirectory(at: machoDir, withIntermediateDirectories: true)

        try Task.checkCancellation()

        // 1. Parse Mach-O Slice Context
        let context = try LCMachOParser.parseSliceContext(
            at: target.executableURL,
            sliceIndex: nil,
            bundleRootURL: target.bundleURL ?? sourceBundleURL,
            rootURL: rootURL,
            needsSecurityScope: needsSecurityScope
        )
        let overview = context.overview
        let header = overview.header
        var targetDiagnostics = overview.diagnostics

        // 2. Write Mach-O structural JSON files
        let storedHeader = LCDumpStoredHeader(
            magic: String(format: "0x%08X", header.magic),
            cpuType: header.cpuType,
            cpuSubtype: header.cpuSubtype,
            architectureName: header.architectureName,
            availableSlices: overview.slices.map(\.architectureName),
            fileType: header.fileType,
            fileTypeName: header.fileTypeName,
            numberOfCommands: header.numberOfCommands,
            sizeOfCommands: header.sizeOfCommands,
            flags: header.flags,
            flagNames: header.flagNames,
            is64Bit: header.is64Bit,
            isPIE: header.isPIE,
            isEncrypted: header.isEncrypted,
            cryptID: header.cryptID,
            uuid: header.uuid,
            platformName: header.platformName,
            minOSVersion: header.minOSVersion,
            sdkVersion: header.sdkVersion,
            sourceVersion: header.sourceVersion,
            entryPointOffset: header.entryPointOffset.map { String(format: "0x%llX", $0) },
            hasChainedFixups: header.hasChainedFixups,
            hasExportsTrie: header.hasExportsTrie,
            hasCodeSignature: header.hasCodeSignature,
            hasObjCMetadata: header.hasObjCMetadata,
            hasSwiftMetadata: header.hasSwiftMetadata,
            usesARC: header.usesARC,
            hasStackCanary: header.hasStackCanary,
            isRestricted: header.isRestricted,
            hasDisabledTweakLoaderMarker: header.hasDisabledTweakLoaderMarker
        )
        try writeJSON(storedHeader, to: machoDir.appendingPathComponent("header.json"))

        let storedSegments = overview.segments.map { seg in
            LCDumpStoredSegment(
                name: seg.name,
                vmAddress: String(format: "0x%llX", seg.vmAddress),
                vmSize: seg.vmSize,
                fileOffset: seg.fileOffset,
                fileSize: seg.fileSize,
                maxProtection: seg.maxProtection,
                initProtection: seg.initProtection,
                protection: seg.protectionString,
                sections: seg.sections.map { sec in
                    LCDumpStoredSection(
                        sectionName: sec.sectionName,
                        segmentName: sec.segmentName,
                        vmAddress: String(format: "0x%llX", sec.vmAddress),
                        size: sec.size,
                        fileOffset: sec.fileOffset,
                        flags: sec.flags
                    )
                }
            )
        }
        try writeJSON(storedSegments, to: machoDir.appendingPathComponent("segments.json"))

        let storedLoadCommands = overview.loadCommands.map { lc in
            LCDumpStoredLoadCommand(
                index: lc.index,
                cmd: lc.cmd,
                name: lc.name,
                cmdSize: lc.cmdSize,
                fileOffset: lc.fileOffset,
                summary: lc.summary
            )
        }
        try writeJSON(storedLoadCommands, to: machoDir.appendingPathComponent("load_commands.json"))

        let storedDylibs = LCDumpStoredDylibsDocument(
            dylibs: overview.dylibs.map { dep in
                LCDumpStoredDylib(
                    index: dep.index,
                    path: dep.path,
                    kind: dep.kind.rawValue,
                    currentVersion: dep.currentVersion,
                    compatibilityVersion: dep.compatibilityVersion,
                    statusNote: dep.statusNote,
                    isPotentiallyBroken: dep.isPotentiallyBroken
                )
            },
            rpaths: overview.rpaths
        )
        try writeJSON(storedDylibs, to: machoDir.appendingPathComponent("dylibs.json"))

        // CodeSign & Entitlements (XML + DER XML)
        let cs = overview.codeSign
        var mergedEntitlements: [LCDumpStoredEntitlement] = cs.entitlementsSummary.map {
            LCDumpStoredEntitlement(key: $0.key, value: $0.value)
        }
        if let derXML = cs.derEntitlementsXML {
            let derParsed = parseEntitlementSummary(fromXML: derXML)
            if mergedEntitlements.isEmpty {
                mergedEntitlements = derParsed
            } else if !derParsed.isEmpty {
                var existingKeys = Set(mergedEntitlements.map(\.key))
                for item in derParsed where existingKeys.insert(item.key).inserted {
                    mergedEntitlements.append(item)
                }
            }
        }

        if let xmlEnt = cs.entitlementsXML, !xmlEnt.isEmpty {
            try xmlEnt.write(to: machoDir.appendingPathComponent("entitlements.plist"), atomically: true, encoding: .utf8)
        }
        if let derXML = cs.derEntitlementsXML, !derXML.isEmpty {
            try derXML.write(to: machoDir.appendingPathComponent("der_entitlements.xml"), atomically: true, encoding: .utf8)
        }

        let storedCodeSign = LCDumpStoredCodeSign(
            isSigned: cs.isSigned,
            isAdHoc: cs.isAdHoc,
            identifier: cs.identifier,
            teamIdentifier: cs.teamIdentifier,
            cdHashHex: cs.cdHashHex,
            hashTypeName: cs.hashTypeName,
            flags: cs.flags,
            flagNames: cs.flagNames,
            hasXMLEntitlements: cs.entitlementsXML != nil,
            hasDEREntitlements: cs.hasDEREntitlements,
            derEntitlementsSize: cs.derEntitlementsSize,
            hasDEREntitlementsXML: cs.derEntitlementsXML != nil,
            hasCMSSignature: cs.hasCMSSignature,
            cmsSignatureSize: cs.cmsSignatureSize,
            kernelSignatureValid: cs.kernelSignatureValid,
            entitlements: mergedEntitlements
        )
        try writeJSON(storedCodeSign, to: machoDir.appendingPathComponent("codesign.json"))

        let storedCompatFindings = overview.compatibilityFindings.map {
            LCDumpStoredCompatibilityFinding(
                id: $0.id,
                severity: $0.severity.rawValue,
                title: $0.title,
                detail: $0.detail
            )
        }
        try writeJSON(
            LCDumpStoredCompatibilityDocument(findings: storedCompatFindings, diagnostics: targetDiagnostics),
            to: machoDir.appendingPathComponent("compatibility.json")
        )

        // Index entitlements & dylibs into FTS5
        let entRelPath: String
        if cs.entitlementsXML != nil {
            entRelPath = "targets/\(slug)/macho/entitlements.plist"
        } else if cs.derEntitlementsXML != nil {
            entRelPath = "targets/\(slug)/macho/der_entitlements.xml"
        } else {
            entRelPath = "targets/\(slug)/macho/codesign.json"
        }
        for ent in mergedEntitlements {
            try ftsWriter.insert(
                targetSlug: slug,
                scope: .entitlements,
                title: ent.key,
                body: "\(ent.key) = \(ent.value)",
                relativeFilePath: entRelPath
            )
        }

        let dylibsRelPath = "targets/\(slug)/macho/dylibs.json"
        for dep in overview.dylibs {
            let baseName = (dep.path as NSString).lastPathComponent
            let notePart = dep.statusNote.map { " — \($0)" } ?? ""
            try ftsWriter.insert(
                targetSlug: slug,
                scope: .dylibs,
                title: baseName.isEmpty ? dep.path : baseName,
                body: "[\(dep.kind.rawValue)] \(dep.path) (\(dep.currentVersion))\(notePart)",
                relativeFilePath: dylibsRelPath
            )
        }

        // 3. Function Starts (streamed line-by-line for standard & fullBundle)
        var functionStartsCount = 0
        if profile != .quickTriage {
            try Task.checkCancellation()
            do {
                let starts = try LCMachOFunctionStartsParser.extractFunctionStarts(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope,
                    maxFunctions: 200_000
                )
                functionStartsCount = starts.count
                if !starts.isEmpty {
                    let writer = LCJSONLineWriter(url: machoDir.appendingPathComponent("function_starts.jsonl"))
                    for fn in starts {
                        try Task.checkCancellation()
                        let row = LCDumpStoredFunctionStartLine(
                            startAddress: String(format: "0x%llX", fn.startAddress),
                            endAddress: fn.endAddress.map { String(format: "0x%llX", $0) },
                            size: fn.size
                        )
                        try writer.write(row)
                    }
                    try writer.finish()
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Function starts extraction skipped: \(error.localizedDescription)")
            }
        }

        // 4. Objective-C Metadata & Headers (with // IMP addresses + Umbrella.h)
        var objcClassesCount = 0
        var objcProtocolsCount = 0
        var objcCategoriesCount = 0
        var hasObjCHeaders = false

        if !header.isEncrypted && overview.selectedSlice.is64Bit && !overview.selectedSlice.isByteSwapped {
            try Task.checkCancellation()
            do {
                let objcDump = try LCMachOObjCDumper.dumpMetadata(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope,
                    maxClasses: 50_000,
                    maxProtocols: 16_000,
                    maxCategories: 16_000
                )
                targetDiagnostics.append(contentsOf: objcDump.diagnostics)
                objcClassesCount = objcDump.classes.count
                objcProtocolsCount = objcDump.protocols.count
                objcCategoriesCount = objcDump.categories.count

                let objcDir = targetDir.appendingPathComponent("objc", isDirectory: true)
                try fm.createDirectory(at: objcDir, withIntermediateDirectories: true)

                let writeIndividualHeaders = (profile != .quickTriage)
                var objcIndex: [LCDumpStoredObjCIndexEntry] = []
                objcIndex.reserveCapacity(objcClassesCount + objcProtocolsCount + objcCategoriesCount)
                var umbrellaRelativePaths: [String] = []

                if writeIndividualHeaders {
                    let protocolsDir = objcDir.appendingPathComponent("protocols", isDirectory: true)
                    let classesDir = objcDir.appendingPathComponent("classes", isDirectory: true)
                    let categoriesDir = objcDir.appendingPathComponent("categories", isDirectory: true)

                    if !objcDump.protocols.isEmpty {
                        try fm.createDirectory(at: protocolsDir, withIntermediateDirectories: true)
                    }
                    if !objcDump.classes.isEmpty {
                        try fm.createDirectory(at: classesDir, withIntermediateDirectories: true)
                    }
                    if !objcDump.categories.isEmpty {
                        try fm.createDirectory(at: categoriesDir, withIntermediateDirectories: true)
                    }

                    var seenProtos = Set<String>()
                    for proto in objcDump.protocols {
                        try Task.checkCancellation()
                        let fileName = uniqueFilename(
                            stem: "\(sanitizedFilename(proto.name))-Protocol",
                            ext: "h",
                            seenLowercased: &seenProtos
                        )
                        let headerText = LCMachOObjCDumper.renderHeader(for: proto, includeAddresses: true)
                        try headerText.write(
                            to: protocolsDir.appendingPathComponent(fileName),
                            atomically: true,
                            encoding: .utf8
                        )
                        let subRel = "protocols/\(fileName)"
                        let dumpRel = "targets/\(slug)/objc/\(subRel)"
                        umbrellaRelativePaths.append(subRel)

                        let methodNames = (proto.requiredClassMethods + proto.requiredInstanceMethods
                            + proto.optionalClassMethods + proto.optionalInstanceMethods).map(\.name)
                        let subtitle = "protocol · \(proto.properties.count) props · \(methodNames.count) methods"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: proto.name,
                            kind: "protocol",
                            subtitle: subtitle,
                            superclassName: nil,
                            className: nil,
                            vmAddress: String(format: "0x%llX", proto.vmAddress),
                            protocols: proto.adoptedProtocols,
                            propertyCount: proto.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(24)),
                            relativePath: dumpRel
                        ))

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: proto.name,
                            body: buildObjCFTSBody(
                                headerLine: "@protocol \(proto.name)",
                                protocols: proto.adoptedProtocols,
                                properties: proto.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: dumpRel
                        )
                    }

                    var seenClasses = Set<String>()
                    for cls in objcDump.classes {
                        try Task.checkCancellation()
                        let fileName = uniqueFilename(
                            stem: sanitizedFilename(cls.name),
                            ext: "h",
                            seenLowercased: &seenClasses
                        )
                        let headerText = LCMachOObjCDumper.renderHeader(for: cls, includeAddresses: true)
                        try headerText.write(
                            to: classesDir.appendingPathComponent(fileName),
                            atomically: true,
                            encoding: .utf8
                        )
                        let subRel = "classes/\(fileName)"
                        let dumpRel = "targets/\(slug)/objc/\(subRel)"
                        umbrellaRelativePaths.append(subRel)

                        let methodNames = (cls.classMethods + cls.instanceMethods).map(\.name)
                        let superText = cls.superclassName.map { ": \($0)" } ?? "root class"
                        let subtitle = "\(superText) · \(cls.properties.count) props · \(methodNames.count) methods"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: cls.name,
                            kind: "class",
                            subtitle: subtitle,
                            superclassName: cls.superclassName,
                            className: nil,
                            vmAddress: String(format: "0x%llX", cls.vmAddress),
                            protocols: cls.protocols,
                            propertyCount: cls.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(24)),
                            relativePath: dumpRel
                        ))

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: cls.name,
                            body: buildObjCFTSBody(
                                headerLine: "@interface \(cls.name)\(cls.superclassName.map { " : \($0)" } ?? "")",
                                protocols: cls.protocols,
                                properties: cls.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: dumpRel
                        )
                    }

                    var seenCategories = Set<String>()
                    for cat in objcDump.categories {
                        try Task.checkCancellation()
                        let fileName = uniqueFilename(
                            stem: "\(sanitizedFilename(cat.className))+\(sanitizedFilename(cat.name))",
                            ext: "h",
                            seenLowercased: &seenCategories
                        )
                        let headerText = LCMachOObjCDumper.renderHeader(for: cat, includeAddresses: true)
                        try headerText.write(
                            to: categoriesDir.appendingPathComponent(fileName),
                            atomically: true,
                            encoding: .utf8
                        )
                        let subRel = "categories/\(fileName)"
                        let dumpRel = "targets/\(slug)/objc/\(subRel)"
                        umbrellaRelativePaths.append(subRel)

                        let methodNames = (cat.classMethods + cat.instanceMethods).map(\.name)
                        let displayTitle = "\(cat.className) (\(cat.name))"
                        let subtitle = "category · \(cat.properties.count) props · \(methodNames.count) methods"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: displayTitle,
                            kind: "category",
                            subtitle: subtitle,
                            superclassName: nil,
                            className: cat.className,
                            vmAddress: String(format: "0x%llX", cat.vmAddress),
                            protocols: cat.protocols,
                            propertyCount: cat.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(24)),
                            relativePath: dumpRel
                        ))

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: displayTitle,
                            body: buildObjCFTSBody(
                                headerLine: "@interface \(cat.className) (\(cat.name))",
                                protocols: cat.protocols,
                                properties: cat.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: dumpRel
                        )
                    }

                    if !umbrellaRelativePaths.isEmpty {
                        let umbrella = LCMachOObjCDumper.renderUmbrellaHeader(
                            binaryName: target.displayName,
                            headerRelativePaths: umbrellaRelativePaths
                        )
                        try umbrella.write(
                            to: objcDir.appendingPathComponent("Umbrella.h"),
                            atomically: true,
                            encoding: .utf8
                        )
                        hasObjCHeaders = true
                    }
                } else {
                    // Quick Triage: index only (no per-header .h file writes)
                    let indexRel = "targets/\(slug)/objc/_index.json"
                    for proto in objcDump.protocols {
                        try Task.checkCancellation()
                        let methodNames = (proto.requiredClassMethods + proto.requiredInstanceMethods
                            + proto.optionalClassMethods + proto.optionalInstanceMethods).map(\.name)
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: proto.name,
                            kind: "protocol",
                            subtitle: "protocol · \(proto.properties.count) props · \(methodNames.count) methods",
                            superclassName: nil,
                            className: nil,
                            vmAddress: String(format: "0x%llX", proto.vmAddress),
                            protocols: proto.adoptedProtocols,
                            propertyCount: proto.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(16)),
                            relativePath: nil
                        ))
                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: proto.name,
                            body: buildObjCFTSBody(
                                headerLine: "@protocol \(proto.name)",
                                protocols: proto.adoptedProtocols,
                                properties: proto.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: indexRel
                        )
                    }
                    for cls in objcDump.classes {
                        try Task.checkCancellation()
                        let methodNames = (cls.classMethods + cls.instanceMethods).map(\.name)
                        let superText = cls.superclassName.map { ": \($0)" } ?? "root class"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: cls.name,
                            kind: "class",
                            subtitle: "\(superText) · \(cls.properties.count) props · \(methodNames.count) methods",
                            superclassName: cls.superclassName,
                            className: nil,
                            vmAddress: String(format: "0x%llX", cls.vmAddress),
                            protocols: cls.protocols,
                            propertyCount: cls.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(16)),
                            relativePath: nil
                        ))
                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: cls.name,
                            body: buildObjCFTSBody(
                                headerLine: "@interface \(cls.name)\(cls.superclassName.map { " : \($0)" } ?? "")",
                                protocols: cls.protocols,
                                properties: cls.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: indexRel
                        )
                    }
                    for cat in objcDump.categories {
                        try Task.checkCancellation()
                        let methodNames = (cat.classMethods + cat.instanceMethods).map(\.name)
                        let displayTitle = "\(cat.className) (\(cat.name))"
                        objcIndex.append(LCDumpStoredObjCIndexEntry(
                            name: displayTitle,
                            kind: "category",
                            subtitle: "category · \(cat.properties.count) props · \(methodNames.count) methods",
                            superclassName: nil,
                            className: cat.className,
                            vmAddress: String(format: "0x%llX", cat.vmAddress),
                            protocols: cat.protocols,
                            propertyCount: cat.properties.count,
                            methodCount: methodNames.count,
                            sampleSelectors: Array(methodNames.prefix(16)),
                            relativePath: nil
                        ))
                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .objc,
                            title: displayTitle,
                            body: buildObjCFTSBody(
                                headerLine: "@interface \(cat.className) (\(cat.name))",
                                protocols: cat.protocols,
                                properties: cat.properties.map(\.name),
                                methods: methodNames
                            ),
                            relativeFilePath: indexRel
                        )
                    }
                }

                try writeJSON(objcIndex, to: objcDir.appendingPathComponent("_index.json"))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Objective-C metadata skipped: \(error.localizedDescription)")
            }
        }

        // 5. Swift Metadata, Conformances, Associated Types & Per-Type Files
        var swiftTypesCount = 0
        var swiftConformancesCount = 0
        var swiftAssociatedTypesCount = 0
        var hasSwiftFiles = false

        if !header.isEncrypted && !overview.selectedSlice.isByteSwapped {
            try Task.checkCancellation()
            do {
                let swiftResult = try LCMachOSwiftParser.parseMetadata(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope
                )
                targetDiagnostics.append(contentsOf: swiftResult.diagnostics)
                swiftTypesCount = swiftResult.types.count
                swiftConformancesCount = swiftResult.conformances.count
                swiftAssociatedTypesCount = swiftResult.associatedTypes.count

                let swiftDir = targetDir.appendingPathComponent("swift", isDirectory: true)
                try fm.createDirectory(at: swiftDir, withIntermediateDirectories: true)

                // Group conformances and associated types by conforming type name
                var conformancesByType: [String: [String]] = [:]
                for conf in swiftResult.conformances {
                    conformancesByType[conf.typeName, default: []].append(conf.protocolName)
                }
                var assocByType: [String: [LCSwiftAssociatedTypeInfo]] = [:]
                for assoc in swiftResult.associatedTypes {
                    assocByType[assoc.conformingTypeName, default: []].append(assoc)
                }

                // Stream conformances.jsonl & associated_types.jsonl
                if !swiftResult.conformances.isEmpty {
                    let confWriter = LCJSONLineWriter(url: swiftDir.appendingPathComponent("conformances.jsonl"))
                    for conf in swiftResult.conformances {
                        try Task.checkCancellation()
                        try confWriter.write(LCDumpStoredSwiftConformanceLine(
                            typeName: conf.typeName,
                            protocolName: conf.protocolName,
                            vmAddress: String(format: "0x%llX", conf.vmAddress)
                        ))
                    }
                    try confWriter.finish()
                }

                if !swiftResult.associatedTypes.isEmpty {
                    let assocWriter = LCJSONLineWriter(url: swiftDir.appendingPathComponent("associated_types.jsonl"))
                    for assoc in swiftResult.associatedTypes {
                        try Task.checkCancellation()
                        try assocWriter.write(LCDumpStoredSwiftAssociatedTypeLine(
                            conformingTypeName: assoc.conformingTypeName,
                            protocolName: assoc.protocolName,
                            mappings: assoc.mappings,
                            vmAddress: String(format: "0x%llX", assoc.vmAddress)
                        ))
                    }
                    try assocWriter.finish()
                }

                let writeIndividualSwiftFiles = (profile != .quickTriage)
                var swiftIndex: [LCDumpStoredSwiftIndexEntry] = []
                swiftIndex.reserveCapacity(swiftTypesCount)

                if writeIndividualSwiftFiles && !swiftResult.types.isEmpty {
                    let typesDir = swiftDir.appendingPathComponent("types", isDirectory: true)
                    try fm.createDirectory(at: typesDir, withIntermediateDirectories: true)

                    let summaryWriter = LCTextLineWriter(url: swiftDir.appendingPathComponent("SwiftSummary.swift"))
                    try summaryWriter.writeLine("//")
                    try summaryWriter.writeLine("//  SwiftSummary.swift")
                    try summaryWriter.writeLine("//  Generated by LiveContainer Binary Inspector for \(target.displayName)")
                    try summaryWriter.writeLine("//  Types: \(swiftTypesCount) | Conformances: \(swiftConformancesCount) | Associated Types: \(swiftAssociatedTypesCount)")
                    try summaryWriter.writeLine("//")
                    try summaryWriter.writeLine("")

                    var seenSwiftFiles = Set<String>()
                    for swiftType in swiftResult.types {
                        try Task.checkCancellation()
                        let protos = Array(Set(conformancesByType[swiftType.name] ?? [])).sorted()
                        let assocs = assocByType[swiftType.name] ?? []

                        let rendered = renderSwiftTypeDeclaration(
                            swiftType,
                            conformances: protos,
                            associatedTypes: assocs
                        )
                        let fileName = uniqueFilename(
                            stem: sanitizedFilename(swiftType.name),
                            ext: "swift",
                            seenLowercased: &seenSwiftFiles
                        )
                        try rendered.write(
                            to: typesDir.appendingPathComponent(fileName),
                            atomically: true,
                            encoding: .utf8
                        )
                        try summaryWriter.writeLine(rendered)
                        try summaryWriter.writeLine("")

                        let dumpRel = "targets/\(slug)/swift/types/\(fileName)"
                        let confPart = protos.isEmpty ? "" : " · \(protos.count) conformances"
                        let subtitle = "\(swiftType.kind.rawValue) · \(swiftType.fields.count) fields\(confPart)"
                        swiftIndex.append(LCDumpStoredSwiftIndexEntry(
                            name: swiftType.name,
                            kind: swiftType.kind.rawValue,
                            subtitle: subtitle,
                            vmAddress: String(format: "0x%llX", swiftType.vmAddress),
                            fieldCount: swiftType.fields.count,
                            conformances: protos,
                            relativePath: dumpRel
                        ))

                        let bodyParts = [
                            "\(swiftType.kind.rawValue) \(swiftType.name)",
                            protos.isEmpty ? "" : "conforms: \(protos.joined(separator: ", "))",
                            swiftType.fields.prefix(40).map { "\($0.name): \($0.typeName)" }.joined(separator: "; ")
                        ].filter { !$0.isEmpty }.joined(separator: " | ")

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .swift,
                            title: swiftType.name,
                            body: String(bodyParts.prefix(2_000)),
                            relativeFilePath: dumpRel
                        )
                    }

                    try summaryWriter.finish()
                    hasSwiftFiles = true
                } else {
                    let indexRel = "targets/\(slug)/swift/_index.json"
                    for swiftType in swiftResult.types {
                        try Task.checkCancellation()
                        let protos = Array(Set(conformancesByType[swiftType.name] ?? [])).sorted()
                        let confPart = protos.isEmpty ? "" : " · \(protos.count) conformances"
                        let subtitle = "\(swiftType.kind.rawValue) · \(swiftType.fields.count) fields\(confPart)"
                        swiftIndex.append(LCDumpStoredSwiftIndexEntry(
                            name: swiftType.name,
                            kind: swiftType.kind.rawValue,
                            subtitle: subtitle,
                            vmAddress: String(format: "0x%llX", swiftType.vmAddress),
                            fieldCount: swiftType.fields.count,
                            conformances: protos,
                            relativePath: nil
                        ))

                        let bodyParts = [
                            "\(swiftType.kind.rawValue) \(swiftType.name)",
                            protos.isEmpty ? "" : "conforms: \(protos.joined(separator: ", "))",
                            swiftType.fields.prefix(32).map { "\($0.name): \($0.typeName)" }.joined(separator: "; ")
                        ].filter { !$0.isEmpty }.joined(separator: " | ")

                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .swift,
                            title: swiftType.name,
                            body: String(bodyParts.prefix(2_000)),
                            relativeFilePath: indexRel
                        )
                    }
                }

                // Index standalone conformances & associated types not already obvious
                let confRel = "targets/\(slug)/swift/conformances.jsonl"
                for conf in swiftResult.conformances.prefix(10_000) {
                    if ftsWriter.insertedCount >= globalFTSBudget { break }
                    try ftsWriter.insert(
                        targetSlug: slug,
                        scope: .swift,
                        title: "\(conf.typeName): \(conf.protocolName)",
                        body: "conformance \(conf.typeName) : \(conf.protocolName) @ \(String(format: "0x%llX", conf.vmAddress))",
                        relativeFilePath: confRel
                    )
                }

                let assocRel = "targets/\(slug)/swift/associated_types.jsonl"
                for assoc in swiftResult.associatedTypes.prefix(5_000) {
                    if ftsWriter.insertedCount >= globalFTSBudget { break }
                    let mappingStr = assoc.mappings.sorted { $0.key < $1.key }
                        .map { "\($0.key)=\($0.value)" }
                        .joined(separator: ", ")
                    try ftsWriter.insert(
                        targetSlug: slug,
                        scope: .swift,
                        title: "\(assoc.conformingTypeName) (\(assoc.protocolName))",
                        body: "associatedtype \(mappingStr)",
                        relativeFilePath: assocRel
                    )
                }

                try writeJSON(swiftIndex, to: swiftDir.appendingPathComponent("_index.json"))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Swift metadata skipped: \(error.localizedDescription)")
            }
        }

        // 6. Symbols (streamed line-by-line to exports.jsonl & symtab.jsonl)
        var exportsCount = 0
        var symtabCount = 0
        if profile != .quickTriage {
            try Task.checkCancellation()
            do {
                let symbolsResult = try LCMachOSymbolsParser.parseSymbols(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope
                )
                targetDiagnostics.append(contentsOf: symbolsResult.diagnostics)

                let symbolsDir = targetDir.appendingPathComponent("symbols", isDirectory: true)
                let exportsWriter = LCJSONLineWriter(url: symbolsDir.appendingPathComponent("exports.jsonl"))
                let symtabWriter = LCJSONLineWriter(url: symbolsDir.appendingPathComponent("symtab.jsonl"))

                let exportsRel = "targets/\(slug)/symbols/exports.jsonl"
                let symtabRel = "targets/\(slug)/symbols/symtab.jsonl"
                let symtabFTSLimit = isPrimaryTarget ? 80_000 : 8_000
                var symtabFTSIndexed = 0

                for sym in symbolsResult.symbols {
                    try Task.checkCancellation()
                    let addrHex = String(format: "0x%llX", sym.address)
                    let row = LCDumpStoredSymbolLine(
                        rawName: sym.rawName,
                        demangledName: sym.demangledName,
                        address: addrHex,
                        scope: sym.scope.rawValue,
                        isSwift: sym.isSwift,
                        isObjC: sym.isObjC
                    )

                    if sym.scope == .exported {
                        try exportsWriter.write(row)
                        exportsCount += 1
                        if ftsWriter.insertedCount < globalFTSBudget {
                            try ftsWriter.insert(
                                targetSlug: slug,
                                scope: .symbols,
                                title: String(sym.demangledName.prefix(240)),
                                body: "\(sym.scope.rawValue) \(addrHex) \(sym.rawName)",
                                relativeFilePath: exportsRel
                            )
                        }
                    } else {
                        try symtabWriter.write(row)
                        symtabCount += 1
                        if symtabFTSIndexed < symtabFTSLimit && ftsWriter.insertedCount < globalFTSBudget {
                            try ftsWriter.insert(
                                targetSlug: slug,
                                scope: .symbols,
                                title: String(sym.demangledName.prefix(240)),
                                body: "\(sym.scope.rawValue) \(addrHex) \(sym.rawName)",
                                relativeFilePath: symtabRel
                            )
                            symtabFTSIndexed += 1
                        }
                    }
                }

                try exportsWriter.finish()
                try symtabWriter.finish()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Symbols extraction skipped: \(error.localizedDescription)")
            }
        }

        // 7. Strings (streamed line-by-line to category .txt files & all.jsonl)
        var stringsCount = 0
        if profile != .quickTriage && !header.isEncrypted {
            try Task.checkCancellation()
            do {
                let stringsResult = try LCMachOStringsParser.extractStrings(
                    context: context,
                    rootURL: rootURL,
                    needsSecurityScope: needsSecurityScope,
                    maxSectionBytes: 8 * 1024 * 1024,
                    maxStrings: 100_000,
                    includeCFStrings: true
                )
                targetDiagnostics.append(contentsOf: stringsResult.diagnostics)
                stringsCount = stringsResult.entries.count

                let stringsDir = targetDir.appendingPathComponent("strings", isDirectory: true)
                let urlsWriter = LCTextLineWriter(url: stringsDir.appendingPathComponent("urls.txt"))
                let schemesWriter = LCTextLineWriter(url: stringsDir.appendingPathComponent("schemes.txt"))
                let pathsWriter = LCTextLineWriter(url: stringsDir.appendingPathComponent("paths.txt"))
                let identifiersWriter = LCTextLineWriter(url: stringsDir.appendingPathComponent("identifiers.txt"))
                let allWriter = LCJSONLineWriter(url: stringsDir.appendingPathComponent("all.jsonl"))

                let generalFTSLimit = isPrimaryTarget ? 50_000 : 5_000
                var generalFTSIndexed = 0

                for entry in stringsResult.entries {
                    try Task.checkCancellation()
                    let addrHex = String(format: "0x%llX", entry.vmAddress)
                    let row = LCDumpStoredStringLine(
                        value: entry.value,
                        category: entry.category.rawValue,
                        section: entry.sectionName,
                        vmAddress: addrHex,
                        fileOffset: entry.fileOffset
                    )
                    try allWriter.write(row)

                    let singleLineValue = entry.value
                        .replacingOccurrences(of: "\r\n", with: "\\n")
                        .replacingOccurrences(of: "\n", with: "\\n")
                        .replacingOccurrences(of: "\r", with: "\\r")

                    let ftsRel: String
                    let shouldIndexInFTS: Bool
                    switch entry.category {
                    case .url:
                        try urlsWriter.writeLine(singleLineValue)
                        ftsRel = "targets/\(slug)/strings/urls.txt"
                        shouldIndexInFTS = ftsWriter.insertedCount < globalFTSBudget
                    case .urlScheme:
                        try schemesWriter.writeLine(singleLineValue)
                        ftsRel = "targets/\(slug)/strings/schemes.txt"
                        shouldIndexInFTS = ftsWriter.insertedCount < globalFTSBudget
                    case .path:
                        try pathsWriter.writeLine(singleLineValue)
                        ftsRel = "targets/\(slug)/strings/paths.txt"
                        shouldIndexInFTS = ftsWriter.insertedCount < globalFTSBudget
                    case .identifier:
                        try identifiersWriter.writeLine(singleLineValue)
                        ftsRel = "targets/\(slug)/strings/identifiers.txt"
                        shouldIndexInFTS = ftsWriter.insertedCount < globalFTSBudget
                    case .general, .all:
                        ftsRel = "targets/\(slug)/strings/all.jsonl"
                        if generalFTSIndexed < generalFTSLimit && ftsWriter.insertedCount < globalFTSBudget {
                            shouldIndexInFTS = true
                            generalFTSIndexed += 1
                        } else {
                            shouldIndexInFTS = false
                        }
                    }

                    if shouldIndexInFTS {
                        try ftsWriter.insert(
                            targetSlug: slug,
                            scope: .strings,
                            title: String(singleLineValue.prefix(240)),
                            body: "\(entry.category.rawValue) \(entry.sectionName) \(addrHex) \(singleLineValue)",
                            relativeFilePath: ftsRel
                        )
                    }
                }

                try urlsWriter.finish()
                try schemesWriter.finish()
                try pathsWriter.finish()
                try identifiersWriter.finish()
                try allWriter.finish()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                targetDiagnostics.append("Strings extraction skipped: \(error.localizedDescription)")
            }
        }

        // 8. Build target manifest & write overview.json
        let counts = LCDumpTargetCounts(
            objcClasses: objcClassesCount,
            objcProtocols: objcProtocolsCount,
            objcCategories: objcCategoriesCount,
            swiftTypes: swiftTypesCount,
            swiftConformances: swiftConformancesCount,
            swiftAssociatedTypes: swiftAssociatedTypesCount,
            functionStarts: functionStartsCount,
            exports: exportsCount,
            symtab: symtabCount,
            strings: stringsCount
        )

        let targetManifest = LCDumpTargetManifest(
            slug: slug,
            kind: target.kind.rawValue,
            displayName: target.displayName,
            relativeBinaryPath: target.relativePath,
            architecture: header.architectureName,
            availableSlices: overview.slices.map(\.architectureName),
            uuid: header.uuid,
            binarySizeBytes: overview.fileSize,
            isEncrypted: header.isEncrypted,
            minOS: header.minOSVersion,
            sdk: header.sdkVersion,
            counts: counts,
            hasObjCHeaders: hasObjCHeaders,
            hasSwiftFiles: hasSwiftFiles
        )

        let storedOverview = LCDumpStoredTargetOverview(
            target: targetManifest,
            header: storedHeader,
            codeSign: storedCodeSign,
            compatibilityFindings: storedCompatFindings,
            diagnostics: targetDiagnostics
        )
        try writeJSON(storedOverview, to: targetDir.appendingPathComponent("overview.json"))

        var compatIssues = 0
        var compatWarnings = 0
        var summaryIssues: [String] = []
        for finding in overview.compatibilityFindings {
            switch finding.severity {
            case .error:
                compatIssues += 1
                summaryIssues.append("- **[Issue][\(target.displayName)] \(finding.title)**: \(finding.detail)")
            case .warning:
                compatWarnings += 1
                summaryIssues.append("- **[Warning][\(target.displayName)] \(finding.title)**: \(finding.detail)")
            case .ok:
                break
            }
        }

        let highlights = extractHighlightEntitlements(from: mergedEntitlements)

        return TargetProcessingOutput(
            manifest: targetManifest,
            compatibilityIssues: compatIssues,
            compatibilityWarnings: compatWarnings,
            highlightEntitlements: highlights,
            summaryIssues: summaryIssues
        )
    }

    // MARK: - Prune Caches Implementation

    nonisolated private static func performPruneCaches(baseDir: URL) throws -> (Int64, [LCDumpIndexEntry]) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: baseDir.path) else {
            return (0, [])
        }

        let children = (try? fm.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var totalFreed: Int64 = 0
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]

        for child in children {
            try Task.checkCancellation()
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let manifestURL = child.appendingPathComponent("manifest.json")
            guard fm.fileExists(atPath: manifestURL.path) else { continue }

            var dumpFreed: Int64 = 0
            if let enumerator = fm.enumerator(
                at: child,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [],
                errorHandler: nil
            ) {
                var urlsToDelete: [(URL, Int64)] = []
                while let fileURL = enumerator.nextObject() as? URL {
                    try Task.checkCancellation()
                    guard LCDumpSearchIndex.prunableCacheFileNames.contains(fileURL.lastPathComponent) else {
                        continue
                    }
                    let rv = try? fileURL.resourceValues(forKeys: resourceKeys)
                    guard rv?.isSymbolicLink != true, rv?.isRegularFile == true else { continue }
                    let size = Int64(rv?.totalFileAllocatedSize ?? rv?.fileAllocatedSize ?? rv?.fileSize ?? 0)
                    urlsToDelete.append((fileURL, size))
                }
                for (fileURL, size) in urlsToDelete {
                    do {
                        try fm.removeItem(at: fileURL)
                        dumpFreed += size
                    } catch {
                        // Best effort per cache file
                    }
                }
            }

            if dumpFreed > 0 {
                totalFreed += dumpFreed
                if let manifest = try? readManifestSync(at: child) {
                    let stats = calculateDirectoryStats(at: child)
                    let updated = manifest.updating(updatedAt: LCDumpJSON.now(), storage: stats)
                    try? writeJSON(updated, to: manifestURL)
                }
            }
        }

        let updatedEntries = rebuildAndSaveIndex(baseDir: baseDir)
        return (totalFreed, updatedEntries)
    }

    // MARK: - Structural Diff Implementation

    nonisolated private static func performDiffDumps(
        oldDumpId: String,
        newDumpId: String,
        baseDir: URL,
        indexCoordinator: LCDumpIndexCoordinator
    ) async throws -> (LCDumpDiffSummary, [LCDumpIndexEntry]) {
        guard oldDumpId != newDumpId else {
            throw LCDumpStoreError.ioFailed("Cannot compare a dump with itself. Select two different snapshots.")
        }

        let oldDir = try validatedDumpDirectory(for: oldDumpId, baseDir: baseDir, mustExist: true)
        let newDir = try validatedDumpDirectory(for: newDumpId, baseDir: baseDir, mustExist: true)

        let oldManifest = try readManifestSync(at: oldDir)
        let newManifest = try readManifestSync(at: newDir)

        let oldSnap = collectDiffSnapshot(dumpDir: oldDir, manifest: oldManifest)
        let newSnap = collectDiffSnapshot(dumpDir: newDir, manifest: newManifest)

        let addedObjC = Array(newSnap.objcClasses.subtracting(oldSnap.objcClasses)).sorted()
        let removedObjC = Array(oldSnap.objcClasses.subtracting(newSnap.objcClasses)).sorted()

        let addedSwift = Array(newSnap.swiftTypes.subtracting(oldSnap.swiftTypes)).sorted()
        let removedSwift = Array(oldSnap.swiftTypes.subtracting(newSnap.swiftTypes)).sorted()

        let addedEnts = Array(newSnap.entitlements.subtracting(oldSnap.entitlements)).sorted()
        let removedEnts = Array(oldSnap.entitlements.subtracting(newSnap.entitlements)).sorted()

        let addedDylibs = Array(newSnap.dylibs.subtracting(oldSnap.dylibs)).sorted()
        let removedDylibs = Array(oldSnap.dylibs.subtracting(newSnap.dylibs)).sorted()

        let createdAt = LCDumpJSON.now()
        let markdown = renderDiffMarkdown(
            oldManifest: oldManifest,
            newManifest: newManifest,
            createdAt: createdAt,
            addedObjCClasses: addedObjC,
            removedObjCClasses: removedObjC,
            addedSwiftTypes: addedSwift,
            removedSwiftTypes: removedSwift,
            addedEntitlements: addedEnts,
            removedEntitlements: removedEnts,
            addedDylibs: addedDylibs,
            removedDylibs: removedDylibs
        )

        let summary = LCDumpDiffSummary(
            oldDumpId: oldDumpId,
            newDumpId: newDumpId,
            createdAt: createdAt,
            addedObjCClasses: addedObjC,
            removedObjCClasses: removedObjC,
            addedSwiftTypes: addedSwift,
            removedSwiftTypes: removedSwift,
            addedEntitlements: addedEnts,
            removedEntitlements: removedEnts,
            addedDylibs: addedDylibs,
            removedDylibs: removedDylibs,
            markdownReport: markdown
        )

        let safeNewComponent = sanitizedPathComponent(newDumpId, fallback: "new")
        let updatedEntries = try await indexCoordinator.runSerialized { _ in
            // Save diffs/vs_<newDumpId>/diff_summary.json & diff.md inside old dump directory if it still exists
            if FileManager.default.fileExists(atPath: oldDir.path) {
                let diffFolder = oldDir
                    .appendingPathComponent("diffs", isDirectory: true)
                    .appendingPathComponent("vs_\(safeNewComponent)", isDirectory: true)
                try FileManager.default.createDirectory(at: diffFolder, withIntermediateDirectories: true)

                try Self.writeJSON(summary, to: diffFolder.appendingPathComponent("diff_summary.json"))
                try markdown.write(
                    to: diffFolder.appendingPathComponent("diff.md"),
                    atomically: true,
                    encoding: .utf8
                )

                // Update storage stats on oldDumpId manifest & index
                let updatedStats = Self.calculateDirectoryStats(at: oldDir)
                let latestOldManifest = (try? Self.readManifestSync(at: oldDir)) ?? oldManifest
                let updatedOldManifest = latestOldManifest.updating(updatedAt: createdAt, storage: updatedStats)
                try? Self.writeJSON(updatedOldManifest, to: oldDir.appendingPathComponent("manifest.json"))
            }
            return Self.rebuildAndSaveIndex(baseDir: baseDir)
        }

        return (summary, updatedEntries)
    }

    private struct DiffSnapshot {
        var objcClasses = Set<String>()
        var swiftTypes = Set<String>()
        var entitlements = Set<String>()
        var dylibs = Set<String>()
    }

    nonisolated private static func collectDiffSnapshot(dumpDir: URL, manifest: LCDumpManifest) -> DiffSnapshot {
        var snap = DiffSnapshot()
        let decoder = LCDumpJSON.makeDecoder()
        let targetsDir = dumpDir.appendingPathComponent("targets", isDirectory: true)

        for target in manifest.targets {
            let tDir = targetsDir.appendingPathComponent(target.slug, isDirectory: true)

            if let data = try? Data(contentsOf: tDir.appendingPathComponent("objc/_index.json")),
               let entries = try? decoder.decode([LCDumpStoredObjCIndexEntry].self, from: data) {
                for entry in entries where entry.kind == "class" {
                    snap.objcClasses.insert(entry.name)
                }
            }

            if let data = try? Data(contentsOf: tDir.appendingPathComponent("swift/_index.json")),
               let entries = try? decoder.decode([LCDumpStoredSwiftIndexEntry].self, from: data) {
                for entry in entries {
                    snap.swiftTypes.insert(entry.name)
                }
            }

            if let data = try? Data(contentsOf: tDir.appendingPathComponent("macho/codesign.json")),
               let cs = try? decoder.decode(LCDumpStoredCodeSign.self, from: data) {
                for ent in cs.entitlements {
                    snap.entitlements.insert("\(ent.key) = \(ent.value)")
                }
            }

            if let data = try? Data(contentsOf: tDir.appendingPathComponent("macho/dylibs.json")),
               let doc = try? decoder.decode(LCDumpStoredDylibsDocument.self, from: data) {
                for dep in doc.dylibs {
                    snap.dylibs.insert(dep.path)
                }
            }
        }

        return snap
    }

    // MARK: - Index Persistence & Self-Healing

    /// Removes orphaned `.staging-*` directories left behind by crashed or terminated dumps,
    /// returning the approximate number of bytes reclaimed.
    nonisolated private static func sweepOrphanedStagingDirectories(
        in baseDir: URL,
        excluding activeStagingNames: Set<String>
    ) -> Int64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: baseDir.path),
              let children = try? fm.contentsOfDirectory(
                  at: baseDir,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                  options: []
              ) else {
            return 0
        }

        var reclaimedBytes: Int64 = 0
        for child in children {
            let name = child.lastPathComponent
            guard name.hasPrefix(".staging-"), !activeStagingNames.contains(name) else {
                continue
            }
            let rv = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard rv?.isSymbolicLink != true, rv?.isDirectory == true else { continue }
            let stats = calculateDirectoryStats(at: child)
            do {
                try fm.removeItem(at: child)
                reclaimedBytes += stats.totalBytes
            } catch {
                // Best effort cleanup
            }
        }
        return reclaimedBytes
    }

    nonisolated private static func loadOrRebuildIndex(baseDir: URL) -> [LCDumpIndexEntry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: baseDir.path) else {
            return []
        }

        let diskDumpIds = Set(discoverDumpDirectoryNames(in: baseDir))
        let indexURL = baseDir.appendingPathComponent("_index.json")

        if let data = try? Data(contentsOf: indexURL) {
            let decoder = LCDumpJSON.makeDecoder()
            let decodedEntries: [LCDumpIndexEntry]?
            if let wrapped = try? decoder.decode(LCDumpIndexFile.self, from: data) {
                decodedEntries = wrapped.entries
            } else if let direct = try? decoder.decode([LCDumpIndexEntry].self, from: data) {
                decodedEntries = direct
            } else {
                decodedEntries = nil
            }

            if let decodedEntries {
                let indexedIds = Set(decodedEntries.map(\.dumpId))
                if indexedIds == diskDumpIds {
                    return decodedEntries.sorted {
                        if $0.createdAt != $1.createdAt {
                            return $0.createdAt > $1.createdAt
                        }
                        return $0.dumpId > $1.dumpId
                    }
                }
            }
        }

        return rebuildAndSaveIndex(baseDir: baseDir)
    }

    nonisolated private static func rebuildAndSaveIndex(baseDir: URL) -> [LCDumpIndexEntry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: baseDir.path) else {
            return []
        }

        var entries: [LCDumpIndexEntry] = []
        for dirName in discoverDumpDirectoryNames(in: baseDir) {
            let dumpDir = baseDir.appendingPathComponent(dirName, isDirectory: true)
            if let manifest = try? readManifestSync(at: dumpDir) {
                entries.append(manifest.makeIndexEntry())
            }
        }

        entries.sort {
            if $0.createdAt != $1.createdAt {
                return $0.createdAt > $1.createdAt
            }
            return $0.dumpId > $1.dumpId
        }

        let indexFile = LCDumpIndexFile(
            schemaVersion: LCDumpManifest.currentSchemaVersion,
            updatedAt: LCDumpJSON.now(),
            entries: entries
        )
        try? writeJSON(indexFile, to: baseDir.appendingPathComponent("_index.json"))
        return entries
    }

    nonisolated private static func discoverDumpDirectoryNames(in baseDir: URL) -> [String] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: baseDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var result: [String] = []
        for child in children {
            let name = child.lastPathComponent
            guard !name.hasPrefix(".") else { continue }
            let isDir = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            guard isDir else { continue }
            let manifestURL = child.appendingPathComponent("manifest.json")
            if fm.fileExists(atPath: manifestURL.path) {
                result.append(name)
            }
        }
        return result
    }

    nonisolated private static func readManifestSync(at dumpDir: URL) throws -> LCDumpManifest {
        let manifestURL = dumpDir.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw LCDumpStoreError.dumpNotFound(dumpDir.lastPathComponent)
        }
        let data = try Data(contentsOf: manifestURL)
        return try LCDumpJSON.makeDecoder().decode(LCDumpManifest.self, from: data)
    }

    // MARK: - Path Validation & Bounded Text Reading

    nonisolated private static func validateSingleComponent(_ component: String) throws {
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

    nonisolated private static func validatedDumpDirectory(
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
    nonisolated private static func resolveSafeRelativeFileURL(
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
    nonisolated private static func readTextPage(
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

    // MARK: - Notes Setup & Helpers

    nonisolated private static func setupNotesDirectory(
        notesDir: URL,
        displayName: String,
        bundleIdentifier: String,
        dumpId: String,
        preservingNotesFrom oldDumpId: String?,
        baseDir: URL
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: notesDir, withIntermediateDirectories: true)

        // Preserve existing notes from previous dump when requested
        if let oldDumpId,
           let oldDir = try? validatedDumpDirectory(for: oldDumpId, baseDir: baseDir, mustExist: true) {
            let oldNotesDir = oldDir.appendingPathComponent("notes", isDirectory: true)
            if let oldFiles = try? fm.contentsOfDirectory(
                at: oldNotesDir,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ) {
                for file in oldFiles {
                    let rv = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard rv?.isSymbolicLink != true, rv?.isRegularFile == true else { continue }
                    let dest = notesDir.appendingPathComponent(file.lastPathComponent)
                    if !fm.fileExists(atPath: dest.path) {
                        try? fm.copyItem(at: file, to: dest)
                    }
                }
            }
        }

        let readmeURL = notesDir.appendingPathComponent("README.md")
        if !fm.fileExists(atPath: readmeURL.path) {
            let readme = """
            # Reverse Engineering Notes — \(displayName)

            - **Dump ID**: `\(dumpId)`
            - **Bundle ID**: `\(bundleIdentifier)`

            Store custom analysis notes, hooks, class observations, and findings in `findings.md` or additional `.md` files inside this `notes/` directory. Notes can be preserved automatically when re-dumping a newer version of this app.
            """
            try readme.write(to: readmeURL, atomically: true, encoding: .utf8)
        }

        let findingsURL = notesDir.appendingPathComponent("findings.md")
        if !fm.fileExists(atPath: findingsURL.path) {
            let starter = """
            # Findings — \(displayName)

            ## Key Classes & Methods

            ## Interesting Endpoints & Strings

            ## Entitlements & Security Notes

            """
            try starter.write(to: findingsURL, atomically: true, encoding: .utf8)
        }
    }

    nonisolated private static func listNoteFileNames(in notesDir: URL) -> [String] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: notesDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map(\.lastPathComponent)
            .sorted()
    }

    // MARK: - Formatting & Renderers

    nonisolated private static func renderSwiftTypeDeclaration(
        _ type: LCSwiftTypeInfo,
        conformances: [String],
        associatedTypes: [LCSwiftAssociatedTypeInfo]
    ) -> String {
        var lines: [String] = [
            "// VM Address: \(String(format: "0x%llX", type.vmAddress))"
        ]
        let confClause = conformances.isEmpty ? "" : ": \(conformances.joined(separator: ", "))"
        lines.append("\(type.kind.rawValue) \(type.name)\(confClause) {")

        for field in type.fields {
            if type.kind == .enumType {
                let indirectPrefix = field.isIndirect ? "indirect " : ""
                if field.typeName == "Any" || field.typeName.isEmpty {
                    lines.append("    \(indirectPrefix)case \(field.name)")
                } else {
                    lines.append("    \(indirectPrefix)case \(field.name)(\(field.typeName))")
                }
            } else {
                let keyword = field.isMutable ? "var" : "let"
                lines.append("    \(keyword) \(field.name): \(field.typeName)")
            }
        }

        if !associatedTypes.isEmpty {
            if !type.fields.isEmpty {
                lines.append("")
            }
            for assoc in associatedTypes {
                lines.append("    // Conformance: \(assoc.protocolName) @ \(String(format: "0x%llX", assoc.vmAddress))")
                for (key, value) in assoc.mappings.sorted(by: { $0.key < $1.key }) {
                    lines.append("    typealias \(key) = \(value)")
                }
            }
        }

        lines.append("}")
        return lines.joined(separator: "\n")
    }

    nonisolated private static func renderDumpSummaryMarkdown(
        manifest: LCDumpManifest,
        bundleInfo: LCDumpStoredBundleInfo,
        compatibilityLines: [String]
    ) -> String {
        let iso = ISO8601DateFormatter()
        var lines: [String] = [
            "# Binary Dump Summary — \(manifest.displayName)",
            "",
            "## Overview",
            "- **Dump ID**: `\(manifest.dumpId)`",
            "- **Profile**: \(manifest.profile.displayName) (`\(manifest.profile.rawValue)`)",
            "- **Bundle ID**: `\(manifest.bundleIdentifier)`",
            "- **Version**: `\(manifest.version)`\(manifest.build.isEmpty ? "" : " (Build `\(manifest.build)`)")",
            "- **Created**: `\(iso.string(from: manifest.createdAt))`",
            "- **Source**: `\(manifest.sourceRelativePath)`",
            "- **Targets**: \(manifest.targetCount) (Encrypted: \(manifest.encryptedTargets))",
            "- **Totals**: \(manifest.totalObjCClasses) ObjC classes, \(manifest.totalObjCProtocols) protocols, \(manifest.totalObjCCategories) categories, \(manifest.totalSwiftTypes) Swift types, \(manifest.totalSymbols) symbols, \(manifest.totalStrings) strings",
            "- **Compatibility Doctor**: \(manifest.compatibilityIssues) issues, \(manifest.compatibilityWarnings) warnings",
        ]

        if !bundleInfo.urlSchemes.isEmpty {
            lines.append("- **URL Schemes**: \(bundleInfo.urlSchemes.map { "`\($0)://`" }.joined(separator: ", "))")
        }

        if !manifest.highlightEntitlements.isEmpty {
            lines.append("")
            lines.append("## Highlight Entitlements")
            for ent in manifest.highlightEntitlements {
                lines.append("- `\(ent)`")
            }
        }

        lines.append("")
        lines.append("## Targets (\(manifest.targets.count))")
        lines.append("")
        lines.append("| Slug | Kind | Arch | Encrypted | ObjC | Swift | Functions | Symbols | Strings |")
        lines.append("| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: |")
        for t in manifest.targets {
            let objcTotal = t.counts.objcClasses + t.counts.objcProtocols + t.counts.objcCategories
            let symTotal = t.counts.exports + t.counts.symtab
            let enc = t.isEncrypted ? "Yes" : "No"
            lines.append("| `\(t.slug)` | \(t.kind) | `\(t.architecture)` | \(enc) | \(objcTotal) | \(t.counts.swiftTypes) | \(t.counts.functionStarts) | \(symTotal) | \(t.counts.strings) |")
        }

        if !compatibilityLines.isEmpty {
            lines.append("")
            lines.append("## Compatibility Findings")
            lines.append(contentsOf: compatibilityLines)
        }

        lines.append("")
        lines.append("## Layout")
        lines.append("- `manifest.json` — Structured dump metadata & storage stats")
        lines.append("- `bundle/` — `info.json`, `Info.plist`, `mobileprovision.json`")
        lines.append("- `targets/<slug>/` — Per-binary Mach-O, ObjC (`Umbrella.h`, `classes/`, `protocols/`, `categories/`), Swift, symbols (`.jsonl`), and strings")
        lines.append("- `notes/` — Persistent Markdown research notes (`findings.md`)")
        lines.append("- `search.sqlite` — SQLite3 FTS5 full-text search index (prunable)")
        lines.append("")

        return lines.joined(separator: "\n")
    }

    nonisolated private static func renderDiffMarkdown(
        oldManifest: LCDumpManifest,
        newManifest: LCDumpManifest,
        createdAt: Date,
        addedObjCClasses: [String],
        removedObjCClasses: [String],
        addedSwiftTypes: [String],
        removedSwiftTypes: [String],
        addedEntitlements: [String],
        removedEntitlements: [String],
        addedDylibs: [String],
        removedDylibs: [String]
    ) -> String {
        let iso = ISO8601DateFormatter()
        var lines: [String] = [
            "# Structural Dump Diff — \(oldManifest.displayName)",
            "",
            "- **Baseline (Old)**: `\(oldManifest.dumpId)` (v\(oldManifest.version))",
            "- **Target (New)**: `\(newManifest.dumpId)` (v\(newManifest.version))",
            "- **Generated**: `\(iso.string(from: createdAt))`",
            "",
            "## Summary",
            "| Category | Added | Removed |",
            "| --- | ---: | ---: |",
            "| Objective-C Classes | +\(addedObjCClasses.count) | -\(removedObjCClasses.count) |",
            "| Swift Types | +\(addedSwiftTypes.count) | -\(removedSwiftTypes.count) |",
            "| Entitlements | +\(addedEntitlements.count) | -\(removedEntitlements.count) |",
            "| Linked Dylibs | +\(addedDylibs.count) | -\(removedDylibs.count) |",
            ""
        ]

        func appendSection(title: String, added: [String], removed: [String], maxPerList: Int = 500) {
            guard !added.isEmpty || !removed.isEmpty else { return }
            lines.append("## \(title)")
            if !added.isEmpty {
                lines.append("### Added (\(added.count))")
                for item in added.prefix(maxPerList) {
                    lines.append("- `+ \(item)`")
                }
                if added.count > maxPerList {
                    lines.append("- _… and \(added.count - maxPerList) more_")
                }
            }
            if !removed.isEmpty {
                lines.append("### Removed (\(removed.count))")
                for item in removed.prefix(maxPerList) {
                    lines.append("- `- \(item)`")
                }
                if removed.count > maxPerList {
                    lines.append("- _… and \(removed.count - maxPerList) more_")
                }
            }
            lines.append("")
        }

        appendSection(title: "Entitlements", added: addedEntitlements, removed: removedEntitlements)
        appendSection(title: "Linked Dylibs", added: addedDylibs, removed: removedDylibs)
        appendSection(title: "Objective-C Classes", added: addedObjCClasses, removed: removedObjCClasses)
        appendSection(title: "Swift Types", added: addedSwiftTypes, removed: removedSwiftTypes)

        return lines.joined(separator: "\n")
    }

    // MARK: - Utility Helpers

    nonisolated private static func buildObjCFTSBody(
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

    nonisolated private static func extractHighlightEntitlements(from entries: [LCDumpStoredEntitlement]) -> [String] {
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

    nonisolated private static func parseEntitlementSummary(fromXML xml: String) -> [LCDumpStoredEntitlement] {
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

    nonisolated private static func parseMobileProvisionToJSON(at url: URL) -> Data? {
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

    nonisolated private static func calculateDirectoryStats(at directoryURL: URL) -> LCDumpStorageStats {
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

    nonisolated private static func writeJSON<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try LCDumpJSON.makePrettyEncoder().encode(value)
        try data.write(to: url, options: .atomic)
    }

    nonisolated private static func computeSourceRelativePath(
        sourceURL: URL,
        docRoot: URL,
        groupDocRoot: URL,
        tweakRoot: URL,
        groupTweakRoot: URL,
        extraRoot: URL? = nil
    ) -> String {
        let candidates = [
            sourceURL.standardizedFileURL.path,
            sourceURL.resolvingSymlinksInPath().standardizedFileURL.path
        ]
        var roots: [URL] = [docRoot, groupDocRoot, tweakRoot, groupTweakRoot]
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

    nonisolated private static func generateUniqueDumpId(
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

    nonisolated private static func makeUniqueTargetSlug(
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

    nonisolated private static func sanitizedPathComponent(_ raw: String, fallback: String) -> String {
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

    nonisolated private static func sanitizedFilename(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
        var cleaned = raw.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        while cleaned.contains("..") {
            cleaned = cleaned.replacingOccurrences(of: "..", with: "_")
        }
        return cleaned.isEmpty ? "Item" : String(cleaned.prefix(100))
    }

    nonisolated private static func uniqueFilename(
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
private final class LCTextLineWriter {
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
private final class LCJSONLineWriter {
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
