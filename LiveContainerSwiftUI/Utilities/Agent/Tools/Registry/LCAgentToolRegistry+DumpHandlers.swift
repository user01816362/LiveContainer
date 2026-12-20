//
//  LCAgentToolRegistry+DumpHandlers.swift
//  LiveContainerSwiftUI
//
//  Organized binary dump creation, search, read, diff, note, and deletion handlers.
//

import Foundation

extension LCAgentToolRegistry {
    // MARK: - Organized Binary Dump Manager Tool Implementations

    @MainActor
    static func executeDumpCreateFromApp(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome {
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawProfile = args["profile"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let includeEmbedded = args["include_embedded_frameworks"]?.boolValue ?? false
        let preserveNotesQuery = args["preserve_notes_from"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let profile: LCDumpProfile
        if !rawProfile.isEmpty {
            guard let parsed = LCDumpProfile(rawValue: rawProfile) else {
                return LCAgentToolExecutionOutcome(
                    content: "Invalid profile '\(rawProfile)'. Allowed values: 'quick_triage', 'standard', or 'full_bundle'.",
                    isError: true
                )
            }
            profile = parsed
        } else {
            profile = includeEmbedded ? .fullBundle : .standard
        }

        let store = LCDumpStore.shared
        var preserveNotesDumpId: String? = nil
        if !preserveNotesQuery.isEmpty {
            if store.entries.isEmpty {
                await store.reloadIndex()
            }
            if let exactId = store.entries.first(where: { $0.dumpId.caseInsensitiveCompare(preserveNotesQuery) == .orderedSame }) {
                preserveNotesDumpId = exactId.dumpId
            } else if let byName = store.entries
                .filter({
                    $0.displayName.caseInsensitiveCompare(preserveNotesQuery) == .orderedSame
                        || $0.bundleIdentifier.caseInsensitiveCompare(preserveNotesQuery) == .orderedSame
                })
                .sorted(by: { $0.createdAt > $1.createdAt })
                .first {
                preserveNotesDumpId = byName.dumpId
            } else {
                guard !preserveNotesQuery.contains("/"),
                      !preserveNotesQuery.contains("\\"),
                      !preserveNotesQuery.contains("\0"),
                      preserveNotesQuery != ".",
                      preserveNotesQuery != "..",
                      !preserveNotesQuery.contains("..") else {
                    return LCAgentToolExecutionOutcome(
                        content: "Invalid preserve_notes_from identifier: '\(preserveNotesQuery)'.",
                        isError: true
                    )
                }
                let candidateDir = store.dumpDirectoryURL(for: preserveNotesQuery)
                guard FileManager.default.fileExists(atPath: candidateDir.path) else {
                    return LCAgentToolExecutionOutcome(
                        content: "Dump '\(preserveNotesQuery)' specified in preserve_notes_from was not found. Call dumps_list to view available dump IDs.",
                        isError: true
                    )
                }
                preserveNotesDumpId = preserveNotesQuery
            }
        }

        var tempCleanupURL: URL? = nil
        defer {
            if let tempCleanupURL {
                LCPackageStagingManager.unregisterActiveSession(tempCleanupURL.lastPathComponent)
                try? FileManager.default.removeItem(at: tempCleanupURL)
            }
        }

        let sourceURL: URL
        let dumpDisplayName: String
        let progressLabel: String
        let resolvedBundleId: String?

        if !sourcePath.isEmpty {
            let resolvedURL: URL
            do {
                resolvedURL = try LCAgentBinaryPatchTools.resolveAllowedLocalPath(sourcePath, preferModules: false)
                try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(resolvedURL)
            } catch {
                return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                return LCAgentToolExecutionOutcome(content: "Source path not found: '\(sourcePath)'.", isError: true)
            }
            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                progressHandler?("Extracting \(resolvedURL.lastPathComponent)…", "Unpacking archive for dump…")
                do {
                    let extracted: (tempDir: URL, appURL: URL) = try await Task.detached(priority: .userInitiated) {
                        let fm = FileManager.default
                        let tempDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)
                        do {
                            if let extractError = LCExtractArchiveAtPath(resolvedURL.path, tempDir.path, .normalizePermissions, nil) {
                                throw LCBinaryPatchError.ioFailed("Failed to extract archive '\(resolvedURL.lastPathComponent)': \(extractError)")
                            }
                            let appURL = try LCAgentBinaryPatchTools.locateAppBundleInExtractedIPA(rootDir: tempDir, fileManager: fm)
                            return (tempDir, appURL)
                        } catch {
                            LCPackageStagingManager.unregisterActiveSession(tempDir.lastPathComponent)
                            try? fm.removeItem(at: tempDir)
                            throw error
                        }
                    }.value
                    tempCleanupURL = extracted.tempDir
                    sourceURL = extracted.appURL
                    dumpDisplayName = ""
                    progressLabel = extracted.appURL.deletingPathExtension().lastPathComponent
                    resolvedBundleId = nil
                } catch {
                    return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
                }
            } else {
                sourceURL = resolvedURL
                dumpDisplayName = isDir.boolValue ? "" : resolvedURL.lastPathComponent
                progressLabel = resolvedURL.deletingPathExtension().lastPathComponent.isEmpty
                    ? resolvedURL.lastPathComponent
                    : resolvedURL.deletingPathExtension().lastPathComponent
                resolvedBundleId = nil
            }
        } else {
            guard !bundleId.isEmpty || !name.isEmpty else {
                return LCAgentToolExecutionOutcome(
                    content: "Provide 'bundle_id', 'name', or 'source_path' to create an Organized Binary Dump.",
                    isError: true
                )
            }

            let model = DataManager.shared.model
            guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
                return LCAgentToolExecutionOutcome(
                    content: "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample)",
                    isError: true
                )
            }

            do {
                try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
            } catch {
                return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
            }

            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                return LCAgentToolExecutionOutcome(
                    content: "Installed app '\(app.displayName)' (\(app.bundleIdentifier)) has no valid .app bundle path on disk.",
                    isError: true
                )
            }

            let appURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            guard FileManager.default.fileExists(atPath: appURL.path) else {
                return LCAgentToolExecutionOutcome(
                    content: "App bundle directory does not exist on disk at '\(bundlePath)'.",
                    isError: true
                )
            }

            sourceURL = appURL
            let displayName = app.appInfo.displayName() ?? app.displayName
            dumpDisplayName = displayName
            progressLabel = displayName
            let rawBundleId = app.appInfo.bundleIdentifier()?.trimmingCharacters(in: .whitespacesAndNewlines)
            resolvedBundleId = (rawBundleId?.isEmpty == false) ? rawBundleId : nil
        }

        do {
            let progressTask: Task<Void, Never>?
            if let progressHandler {
                progressHandler("Dumping \(progressLabel)…", "0% · Starting static dump…")
                progressTask = Task { @MainActor in
                    var lastDetail = ""
                    while !Task.isCancelled {
                        if let prog = store.activeProgress {
                            let pct = Int((min(max(prog.fraction, 0), 1) * 100).rounded())
                            let targetPart = prog.totalTargets > 1
                                ? " (\(prog.completedTargets)/\(prog.totalTargets): \(prog.currentTargetName))"
                                : ""
                            let detail = "\(pct)% · \(prog.phase)\(targetPart)"
                            if detail != lastDetail {
                                lastDetail = detail
                                progressHandler("Dumping \(progressLabel)…", detail)
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(200))
                    }
                }
            } else {
                progressTask = nil
            }
            defer {
                progressTask?.cancel()
            }

            let manifest = try await store.createDump(
                sourceURL: sourceURL,
                displayName: dumpDisplayName,
                bundleIdentifier: resolvedBundleId,
                profile: profile,
                rootURL: nil,
                needsSecurityScope: false,
                preservingNotesFrom: preserveNotesDumpId
            )
            progressHandler?("Dumping \(progressLabel)…", "100% · Dump complete")

            let dumpDir = store.dumpDirectoryURL(for: manifest.dumpId)
            let sizeText = ByteCountFormatter.string(fromByteCount: manifest.storage.totalBytes, countStyle: .file)
            let totalFunctionStarts = manifest.targets.reduce(0) { $0 + $1.counts.functionStarts }
            let totalSwiftConformances = manifest.targets.reduce(0) { $0 + $1.counts.swiftConformances }
            let totalExports = manifest.targets.reduce(0) { $0 + $1.counts.exports }
            let totalSymtab = manifest.targets.reduce(0) { $0 + $1.counts.symtab }
            let hasObjCHeaders = manifest.targets.contains(where: \.hasObjCHeaders)

            // Inspect entitlements status from manifest highlights and extracted artifacts on disk.
            let fm = FileManager.default
            var entitlementFiles: [String] = []
            for target in manifest.targets {
                let xmlRel = "targets/\(target.slug)/macho/entitlements.plist"
                let derRel = "targets/\(target.slug)/macho/der_entitlements.xml"
                if fm.fileExists(atPath: dumpDir.appendingPathComponent(xmlRel).path) {
                    entitlementFiles.append(xmlRel)
                } else if fm.fileExists(atPath: dumpDir.appendingPathComponent(derRel).path) {
                    entitlementFiles.append(derRel)
                }
            }

            let entitlementsStatus: String
            if !manifest.highlightEntitlements.isEmpty {
                let preview = manifest.highlightEntitlements.prefix(12).joined(separator: ", ")
                let suffix = manifest.highlightEntitlements.count > 12 ? " (+\(manifest.highlightEntitlements.count - 12) more)" : ""
                let fileHint = entitlementFiles.first.map { " | file=\($0)" } ?? ""
                entitlementsStatus = "present (\(manifest.highlightEntitlements.count) highlighted: \(preview)\(suffix))\(fileHint)"
            } else if let firstEnt = entitlementFiles.first {
                entitlementsStatus = "extracted (\(entitlementFiles.count) target file(s), e.g. \(firstEnt))"
            } else {
                entitlementsStatus = "none extracted (unsigned / ad-hoc or empty entitlements blob)"
            }

            let mainSlug = manifest.targets.first?.slug ?? "main"
            var lines: [String] = [
                "dump_id: \(manifest.dumpId)",
                "Created Organized Static Binary Dump:",
                "- folder: Dumps/\(dumpDir.lastPathComponent)/ (\(manifest.storage.fileCount) file(s), \(sizeText))",
                "- app: \(manifest.displayName) (\(manifest.bundleIdentifier) v\(manifest.version) build \(manifest.build))",
                "- profile: \(manifest.profile.displayName) (\(manifest.profile.rawValue))",
                "- targets: \(manifest.targetCount) (encrypted=\(manifest.encryptedTargets), compat_issues=\(manifest.compatibilityIssues), warnings=\(manifest.compatibilityWarnings))",
                "- objc: \(manifest.totalObjCClasses) classes, \(manifest.totalObjCProtocols) protocols, \(manifest.totalObjCCategories) categories\(hasObjCHeaders ? " (full method headers with // IMP generated)" : "")",
                "- swift: \(manifest.totalSwiftTypes) nominal types, \(totalSwiftConformances) conformances",
                "- functions: \(totalFunctionStarts) LC_FUNCTION_STARTS entries",
                "- symbols: \(manifest.totalSymbols) total (exports=\(totalExports), symtab=\(totalSymtab))",
                "- entitlements: \(entitlementsStatus)",
                "- strings: \(manifest.totalStrings) extracted & indexed"
            ]

            if let preserveNotesDumpId {
                lines.append("- preserved notes from: \(preserveNotesDumpId) (notes: \(manifest.notes.isEmpty ? "none" : manifest.notes.joined(separator: ", ")))")
            }

            if !manifest.targets.isEmpty {
                lines.append("- target breakdown:")
                for target in manifest.targets.prefix(30) {
                    let encTag = target.isEncrypted ? ", ENCRYPTED" : ""
                    lines.append(
                        "  - slug=\(target.slug) | \(target.displayName) (\(target.kind), \(target.architecture)\(encTag)) | objc=\(target.counts.objcClasses), swift=\(target.counts.swiftTypes), funcs=\(target.counts.functionStarts), strings=\(target.counts.strings)"
                    )
                }
                if manifest.targets.count > 30 {
                    lines.append("  … (\(manifest.targets.count - 30) more target(s) omitted; call dump_summary for full list)")
                }
            }

            lines.append("""

            Recommended next steps:
            1. `dump_summary(dump_id: "\(manifest.dumpId)")` — read SUMMARY.md overview and full target list.
            2. `dump_search(dump_id: "\(manifest.dumpId)", query: "<term>", scope: "all|objc|swift|symbols|strings|entitlements|dylibs")` — fast SQLite FTS5 search across classes, methods, Swift types, URLs, and symbols.
            3. `dump_read_file(dump_id: "\(manifest.dumpId)", relative_path: "targets/\(mainSlug)/objc/Umbrella.h")` (or paths returned by `dump_search`) — inspect generated ObjC/Swift headers, entitlements, and strings.
            4. `dump_write_note(dump_id: "\(manifest.dumpId)", content: "...")` — save reverse-engineering findings into persistent `notes/findings.md`.
            """)

            return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n"), limit: 24_000))
        } catch {
            return LCAgentToolExecutionOutcome(
                content: "Failed to create static dump for '\(progressLabel)': \(error.localizedDescription)",
                isError: true
            )
        }
    }

    @MainActor
    static func executeDumpDelete(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return LCAgentToolExecutionOutcome(
                content: "Deleting a binary dump is destructive and requires explicit confirm=true.",
                isError: true
            )
        }
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }
        guard !dumpId.contains("/"),
              !dumpId.contains("\\"),
              !dumpId.contains("\0"),
              dumpId != ".",
              dumpId != "..",
              !dumpId.contains("..") else {
            return LCAgentToolExecutionOutcome(content: "Invalid dump identifier: '\(dumpId)'.", isError: true)
        }

        let store = LCDumpStore.shared
        if store.entries.isEmpty {
            await store.reloadIndex()
        }
        let existingEntry = store.entries.first(where: { $0.dumpId == dumpId })
        let dumpDir = store.dumpDirectoryURL(for: dumpId)
        guard existingEntry != nil || FileManager.default.fileExists(atPath: dumpDir.path) else {
            return LCAgentToolExecutionOutcome(
                content: "Binary dump '\(dumpId)' was not found. Call dumps_list to view available dump IDs.",
                isError: true
            )
        }

        do {
            try await store.deleteDump(dumpId: dumpId)
            if let entry = existingEntry {
                return LCAgentToolExecutionOutcome(
                    content: "Deleted binary dump '\(dumpId)' (\(entry.displayName), \(entry.bundleIdentifier) v\(entry.version))."
                )
            }
            return LCAgentToolExecutionOutcome(
                content: "Deleted binary dump '\(dumpId)'."
            )
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    static func executeDumpsList(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let query = (args["query"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let store = LCDumpStore.shared
        if store.entries.isEmpty {
            await store.reloadIndex()
        }
        let entries = store.entries

        let filtered = entries.filter { entry in
            guard !query.isEmpty else { return true }
            return entry.dumpId.localizedCaseInsensitiveContains(query)
                || entry.displayName.localizedCaseInsensitiveContains(query)
                || entry.bundleIdentifier.localizedCaseInsensitiveContains(query)
                || entry.version.localizedCaseInsensitiveContains(query)
        }

        if filtered.isEmpty {
            return LCAgentToolExecutionOutcome(
                content: query.isEmpty
                    ? "No binary dumps found in LiveContainer's Dump Manager."
                    : "No binary dumps matched '\(query)'."
            )
        }

        let lines = filtered.map { e in
            let sizeText = ByteCountFormatter.string(fromByteCount: e.totalBytes, countStyle: .file)
            return "- \(e.dumpId) | \(e.displayName) (\(e.bundleIdentifier) v\(e.version)) | arch=\(e.architecture) | profile=\(e.profile.rawValue) | targets=\(e.targetCount) | objc=\(e.totalObjCClasses) | swift=\(e.totalSwiftTypes) | symbols=\(e.totalSymbols) | encrypted=\(e.encryptedTargets) | issues=\(e.compatibilityIssues) | size=\(sizeText)"
        }
        return LCAgentToolExecutionOutcome(
            content: truncateOutput("Binary dumps (\(filtered.count)):\n" + lines.joined(separator: "\n"))
        )
    }

    @MainActor
    static func executeDumpSummary(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }

        do {
            let store = LCDumpStore.shared
            let manifest = try await store.loadManifest(dumpId: dumpId)
            let summaryMD = (try? await store.loadSummaryMarkdown(dumpId: dumpId)) ?? ""

            var lines: [String] = [
                "Manifest for \(manifest.dumpId):",
                "- app: \(manifest.displayName) (\(manifest.bundleIdentifier) v\(manifest.version) build \(manifest.build))",
                "- profile: \(manifest.profile.displayName)",
                "- totals: ObjC classes=\(manifest.totalObjCClasses), protocols=\(manifest.totalObjCProtocols), categories=\(manifest.totalObjCCategories), Swift types=\(manifest.totalSwiftTypes), symbols=\(manifest.totalSymbols), strings=\(manifest.totalStrings)",
                "- targets (\(manifest.targets.count), encrypted=\(manifest.encryptedTargets)):"
            ]
            for target in manifest.targets.prefix(40) {
                lines.append("  - slug=\(target.slug) | \(target.displayName) (\(target.kind), \(target.architecture)\(target.isEncrypted ? ", ENCRYPTED" : "")) | objc=\(target.counts.objcClasses), swift=\(target.counts.swiftTypes), strings=\(target.counts.strings)")
            }
            if !manifest.notes.isEmpty {
                lines.append("- notes: \(manifest.notes.joined(separator: ", "))")
            }
            if !summaryMD.isEmpty {
                lines.append("\n--- SUMMARY.md ---\n\(summaryMD)")
            }
            return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n"), limit: 24_000))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    static func executeDumpSearch(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }
        guard let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'query'.", isError: true)
        }
        let scopeRaw = (args["scope"]?.stringValue ?? "all").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let scope = LCDumpSearchScope(rawValue: scopeRaw) ?? .all
        let targetSlug = args["target_slug"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(max(1, args["limit"]?.intValue ?? 30), 100)
        let offset = max(0, args["offset"]?.intValue ?? 0)

        do {
            let hits = try await LCDumpStore.shared.searchDump(
                dumpId: dumpId,
                query: query,
                scope: scope,
                targetSlug: (targetSlug?.isEmpty == false) ? targetSlug : nil,
                limit: limit,
                offset: offset
            )

            if hits.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "No hits for '\(query)' in dump '\(dumpId)' (scope=\(scope.rawValue), offset=\(offset))."
                )
            }

            let lines = hits.enumerated().map { idx, hit -> String in
                let pathPart = hit.relativeFilePath.map { " | file=\($0)" } ?? ""
                return "[\(offset + idx + 1)] [\(hit.scope.rawValue)/\(hit.targetSlug)] \(hit.title) — \(hit.subtitle)\(pathPart)"
            }
            let header = "Dump '\(dumpId)' search hits (\(hits.count), offset=\(offset), scope=\(scope.rawValue)):"
            return LCAgentToolExecutionOutcome(content: truncateOutput(header + "\n" + lines.joined(separator: "\n")))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    static func executeDumpReadFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }
        guard let relPath = args["relative_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !relPath.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'relative_path'.", isError: true)
        }
        let startLine = max(1, args["start_line"]?.intValue ?? 1)
        let maxLines = min(max(1, args["max_lines"]?.intValue ?? 200), 400)

        do {
            let content = try await LCDumpStore.shared.readRelativeTextFile(
                dumpId: dumpId,
                relativePath: relPath,
                maxLines: maxLines,
                startLine: startLine
            )
            let header = "Dump '\(dumpId)' file '\(relPath)' (start_line=\(startLine), max_lines=\(maxLines)):\n"
            return LCAgentToolExecutionOutcome(content: truncateOutput(header + content))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    static func executeDumpDiff(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let oldId = args["old_dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !oldId.isEmpty,
              let newId = args["new_dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !newId.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "Missing required parameters 'old_dump_id' and 'new_dump_id'.",
                isError: true
            )
        }

        do {
            let diff = try await LCDumpStore.shared.diffDumps(oldDumpId: oldId, newDumpId: newId)
            let summary = """
            Structural diff: \(diff.oldDumpId) -> \(diff.newDumpId)
            - ObjC classes: +\(diff.addedObjCClasses.count) / -\(diff.removedObjCClasses.count)
            - Swift types: +\(diff.addedSwiftTypes.count) / -\(diff.removedSwiftTypes.count)
            - Entitlements: +\(diff.addedEntitlements.count) / -\(diff.removedEntitlements.count)
            - Dylibs: +\(diff.addedDylibs.count) / -\(diff.removedDylibs.count)

            \(diff.markdownReport)
            """
            return LCAgentToolExecutionOutcome(content: truncateOutput(summary, limit: 24_000))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    @MainActor
    static func executeDumpWriteNote(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let dumpId = args["dump_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !dumpId.isEmpty else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'dump_id'.", isError: true)
        }
        guard let content = args["content"]?.stringValue else {
            return LCAgentToolExecutionOutcome(content: "Missing required parameter 'content'.", isError: true)
        }
        let fileName = args["file_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = (fileName?.isEmpty == false) ? fileName! : "findings.md"
        let append = args["append"]?.boolValue ?? true
        let explicitBookmarks = args["bookmarks"]?.arrayValue

        do {
            try await LCDumpStore.shared.saveNote(
                dumpId: dumpId,
                fileName: resolvedName,
                content: content,
                append: append
            )
            let savedBookmarks = await Task.detached(priority: .utility) {
                LCAgentContextCompactor.mergeBookmarksForDump(
                    dumpId: dumpId,
                    noteContent: content,
                    explicitBookmarks: explicitBookmarks
                )
            }.value
            let bmSuffix = savedBookmarks > 0 ? " Merged \(savedBookmarks) RE bookmark(s) into notes/re_bookmarks.json." : ""
            return LCAgentToolExecutionOutcome(
                content: "\(append ? "Appended to" : "Saved") note 'notes/\(resolvedName)' in dump '\(dumpId)'.\(bmSuffix)"
            )
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }
}
