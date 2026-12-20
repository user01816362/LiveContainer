//
//  LCDumpProcessingPipeline.swift
//  LiveContainerSwiftUI
//
//  Nonisolated dump creation orchestration, source bundle inspection,
//  and per-target Mach-O processing coordinator.
//

import Foundation

// MARK: - Nonisolated Dump Creation Pipeline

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

    nonisolated static func performCreateDump(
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
        moduleRoot: URL,
        groupModuleRoot: URL,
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
            moduleRoot: moduleRoot,
            groupModuleRoot: groupModuleRoot,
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
            hasDisabledModuleLoaderMarker: header.hasDisabledModuleLoaderMarker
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

        let extractContext = TargetExtractionContext(
            target: target,
            slug: slug,
            isPrimaryTarget: isPrimaryTarget,
            profile: profile,
            rootURL: rootURL,
            needsSecurityScope: needsSecurityScope,
            targetDir: targetDir,
            machoDir: machoDir,
            sliceContext: context,
            ftsWriter: ftsWriter,
            globalFTSBudget: globalFTSBudget
        )

        // 3. Function Starts (streamed line-by-line for standard & fullBundle)
        let functionStartsCount = try extractTargetFunctionStarts(extractContext, diagnostics: &targetDiagnostics)

        // 4. Objective-C Metadata & Headers (with // IMP addresses + Umbrella.h)
        let (objcClassesCount, objcProtocolsCount, objcCategoriesCount, hasObjCHeaders) =
            try extractTargetObjCMetadata(extractContext, diagnostics: &targetDiagnostics)

        // 5. Swift Metadata, Conformances, Associated Types & Per-Type Files
        let (swiftTypesCount, swiftConformancesCount, swiftAssociatedTypesCount, hasSwiftFiles) =
            try extractTargetSwiftMetadata(extractContext, diagnostics: &targetDiagnostics)

        // 6. Symbols (streamed line-by-line to exports.jsonl & symtab.jsonl)
        let (exportsCount, symtabCount) = try extractTargetSymbols(extractContext, diagnostics: &targetDiagnostics)

        // 7. Strings (streamed line-by-line to category .txt files & all.jsonl)
        let stringsCount = try extractTargetStrings(extractContext, diagnostics: &targetDiagnostics)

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
}
