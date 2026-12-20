//
//  LCDumpIndexAndDiff.swift
//  LiveContainerSwiftUI
//
//  Cache pruning, structural version diff persistence, `_index.json`
//  self-healing, notes setup, and Markdown/Swift declaration renderers.
//

import Foundation

extension LCDumpStore {

    // MARK: - Prune Caches Implementation

    nonisolated static func performPruneCaches(baseDir: URL) throws -> (Int64, [LCDumpIndexEntry]) {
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

    nonisolated static func performDiffDumps(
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

        let createdAt = LCDumpJSON.now()
        let summary = try LCDumpDeepDiffEngine.computeDiff(
            oldDir: oldDir,
            oldManifest: oldManifest,
            newDir: newDir,
            newManifest: newManifest,
            createdAt: createdAt
        )
        let markdown = summary.markdownReport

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

    // MARK: - Index Persistence & Self-Healing

    /// Removes orphaned `.staging-*` directories left behind by crashed or terminated dumps,
    /// returning the approximate number of bytes reclaimed.
    nonisolated static func sweepOrphanedStagingDirectories(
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

    nonisolated static func loadOrRebuildIndex(baseDir: URL) -> [LCDumpIndexEntry] {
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

    nonisolated static func rebuildAndSaveIndex(baseDir: URL) -> [LCDumpIndexEntry] {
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

    nonisolated static func readManifestSync(at dumpDir: URL) throws -> LCDumpManifest {
        let manifestURL = dumpDir.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw LCDumpStoreError.dumpNotFound(dumpDir.lastPathComponent)
        }
        let data = try Data(contentsOf: manifestURL)
        return try LCDumpJSON.makeDecoder().decode(LCDumpManifest.self, from: data)
    }

    // MARK: - Notes Setup & Helpers

    nonisolated static func setupNotesDirectory(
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

    nonisolated static func listNoteFileNames(in notesDir: URL) -> [String] {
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

    nonisolated static func renderSwiftTypeDeclaration(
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

    nonisolated static func renderDumpSummaryMarkdown(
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
}
