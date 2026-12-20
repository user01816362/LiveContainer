//
//  LCAgentBinaryPatchTools+IPARepackAndPackage.swift
//  LiveContainerSwiftUI
//
//  Composable IPA repacking/module injection/signing (`ipa_repack_and_sign`),
//  `PatchedIPAs` listing/management (`patched_ipas_list`), and signing helpers.
//

import Foundation
import ObjectiveC

extension LCAgentBinaryPatchTools {
    // MARK: - Tool 3: ipa_repack_and_sign

    struct ModuleInjectionRequest: Sendable {
        let url: URL
        let sourceLabel: String
        let weakLink: Bool
        let injectIntoExtensions: Bool
    }

    struct MachOEditRequest: Sendable {
        let binaryRelativePath: String?
        let action: String
        let path: String?
        let oldPath: String?
        let newPath: String?
        let weakLink: Bool
    }

    struct ScopedBinaryPatchRequest: Sendable {
        let binaryRelativePath: String?
        let expectedUUID: String?
        let spec: LCMachOBinaryEngine.PatchSpec
    }

    static func executeIPARepackAndSign(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        do {
            // 1. Validate signing_mode & certificate up-front before doing heavy work.
            let signingMode = (args["signing_mode"]?.stringValue ?? "unsigned")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard signingMode == "unsigned" || signingMode == "livecontainer_cert" || signingMode == "adhoc" else {
                return LCAgentToolExecutionOutcome(
                    content: "Invalid signing_mode '\(signingMode)'. Allowed values: 'unsigned', 'livecontainer_cert', 'adhoc'.",
                    isError: true
                )
            }
            if signingMode == "livecontainer_cert" {
                guard LCUtils.certificateData() != nil && LCSharedUtils.certificatePassword() != nil else {
                    return LCAgentToolExecutionOutcome(
                        content: "signing_mode 'livecontainer_cert' requires an imported LiveContainer signing certificate and password. Configure a certificate in LiveContainer Settings, or use signing_mode: 'unsigned' or 'adhoc'.",
                        isError: true
                    )
                }
            }

            let installAfter = args["install_to_livecontainer"]?.boolValue ?? false
            let replaceExisting = args["replace_existing"]?.boolValue ?? true
            let explicitOutputName = args["output_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

            // Parse optional operation inputs before staging so invalid JSON fails fast.
            let moduleRequests = try parseModuleInjectionRequests(args["inject_modules"]?.arrayValue)
            let removeComponentQueries = (args["remove_components"]?.arrayValue ?? [])
                .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let machoEdits = try parseMachOEditRequests(args["macho_edits"]?.arrayValue)
            let scopedBinaryPatches = try parseScopedBinaryPatchRequests(args["binary_patches"]?.arrayValue)
            let metadataObj = args["metadata"]?.objectValue

            // 2. Stage source into an isolated LCPackageStagingSession.
            await emitProgress(progressHandler, stage: "Staging", detail: "Staging app bundle into isolated workspace…")
            let stagedSource = try await stageSourceForRepack(args: args, progressHandler: progressHandler)
            let session = stagedSource.session
            defer { session.cleanup(deleteSourceIPA: false) }

            // 3. Inspect staged bundle & capture original entitlements (useful for adhoc signing).
            await emitProgress(progressHandler, stage: "Inspecting", detail: "Inspecting staged bundle metadata & components…")
            let snapshot = try await LCPackageStagingManager.inspectStagedBundle(
                at: session.stagedAppURL,
                mode: .standaloneExport
            )
            let capturedEntitlementsXML: String? = await lcRunOffMainNoThrow {
                guard let mainExec = LCBoundedFileReader.resolveMachOExecutableURL(for: session.stagedAppURL) else {
                    return nil
                }
                let xml: String? = getExecutableEntitlementXML(mainExec.path)
                if let xml, !xml.isEmpty {
                    return xml
                }
                return nil
            }

            // 4. Resolve components to remove.
            var removedIDs = Set<String>()
            var removedLabels: [String] = []
            if !removeComponentQueries.isEmpty {
                for query in removeComponentQueries {
                    let matched = matchComponents(query: query, in: snapshot.components)
                    if matched.isEmpty {
                        let available = snapshot.components.prefix(25).map { "\($0.name) (\($0.bundleRelativePath ?? $0.subtitle))" }.joined(separator: ", ")
                        throw LCBinaryPatchError.invalidArgument(
                            "Component '\(query)' not found in staged bundle. Available components: \(available.isEmpty ? "(none)" : available)"
                        )
                    }
                    for comp in matched {
                        if removedIDs.insert(comp.id).inserted {
                            removedLabels.append("\(comp.name) [\(comp.kind.rawValue)]")
                        }
                    }
                }
            }

            // 5. Inspect queued modules via LCModuleDependencyResolver.
            var queuedModules: [LCPackageQueuedModule] = []
            if !moduleRequests.isEmpty {
                await emitProgress(progressHandler, stage: "Modules", detail: "Inspecting \(moduleRequests.count) module payload(s)…")
                for req in moduleRequests {
                    var inspected = try await LCModuleDependencyResolver.inspectModuleFile(
                        at: req.url,
                        sourceLabel: req.sourceLabel
                    )
                    inspected.weakLink = req.weakLink
                    inspected.injectIntoExtensions = req.injectIntoExtensions
                    queuedModules.append(inspected)
                }
            }

            // 6. Build metadata draft.
            var metadataDraft = snapshot.metadata
            var metadataChanges: [String] = []
            if let meta = metadataObj {
                if let v = meta["display_name"]?.stringValue {
                    metadataDraft.displayName = v
                    metadataChanges.append("display_name=\(v)")
                }
                if let v = meta["bundle_name"]?.stringValue {
                    metadataDraft.bundleName = v
                    metadataChanges.append("bundle_name=\(v)")
                }
                if let v = meta["bundle_id"]?.stringValue {
                    metadataDraft.bundleIdentifier = v
                    metadataChanges.append("bundle_id=\(v)")
                }
                if let v = meta["short_version"]?.stringValue {
                    metadataDraft.shortVersion = v
                    metadataChanges.append("short_version=\(v)")
                }
                if let v = meta["build_version"]?.stringValue {
                    metadataDraft.buildVersion = v
                    metadataChanges.append("build_version=\(v)")
                }
                if let v = meta["min_ios_version"]?.stringValue {
                    metadataDraft.minimumOSVersion = v
                    metadataChanges.append("min_ios_version=\(v)")
                }
                if let v = meta["update_extension_bundle_ids"]?.boolValue {
                    metadataDraft.updateExtensionBundleIds = v
                    metadataChanges.append("update_extension_bundle_ids=\(v)")
                }
                if let v = meta["update_localized_names"]?.boolValue {
                    metadataDraft.updateLocalizedNames = v
                    metadataChanges.append("update_localized_names=\(v)")
                }
                if let v = meta["remove_supported_devices"]?.boolValue {
                    metadataDraft.removeSupportedDevices = v
                    metadataChanges.append("remove_supported_devices=\(v)")
                }
                if let v = meta["enable_file_sharing"]?.boolValue {
                    metadataDraft.enableFileSharing = v
                    metadataChanges.append("enable_file_sharing=\(v)")
                }
                if let v = meta["remove_url_schemes"]?.boolValue {
                    metadataDraft.removeURLSchemes = v
                    metadataChanges.append("remove_url_schemes=\(v)")
                }
            }

            // 7. Apply LCPackagePatchPipeline edits (unpatch LC hooks, remove components, inject modules + ElleKit/Substrate remap, metadata, strip old signatures).
            let plan = LCPackageEditPlan(
                mode: .standaloneExport,
                metadata: metadataDraft,
                removedComponentIDs: removedIDs,
                allComponents: snapshot.components,
                queuedModules: queuedModules
            )
            await emitProgress(progressHandler, stage: "Pipeline", detail: "Applying package edits, module injection & metadata…")
            try await LCPackagePatchPipeline.applyEdits(plan: plan, to: session.stagedAppURL) { prog in
                if let progressHandler {
                    let stageText = prog.stage
                    Task { @MainActor in
                        progressHandler("Pipeline", stageText)
                    }
                }
            }

            // 8. Apply direct Mach-O load-command edits (if any).
            var appliedMachOEdits: [String] = []
            if !machoEdits.isEmpty {
                await emitProgress(progressHandler, stage: "Mach-O Edits", detail: "Applying \(machoEdits.count) Mach-O load-command edit(s)…")
                appliedMachOEdits = try await lcRunOffMain { () throws -> [String] in
                    var descriptions: [String] = []
                    for edit in machoEdits {
                        let targetURL = try resolveBinaryInsideBundle(
                            bundleURL: session.stagedAppURL,
                            relativePath: edit.binaryRelativePath
                        )
                        let relDesc = edit.binaryRelativePath ?? targetURL.lastPathComponent
                        switch edit.action {
                        case "remove_dylib":
                            guard let p = edit.path, !p.isEmpty else {
                                throw LCBinaryPatchError.invalidArgument("macho_edits action 'remove_dylib' requires 'path'.")
                            }
                            if let err = LCMachORemoveDylibsAtPath(targetURL.path, [p]) {
                                throw LCBinaryPatchError.machOEditFailed(err)
                            }
                            descriptions.append("remove_dylib(\(relDesc)): \(p)")
                        case "change_dylib":
                            guard let oldP = edit.oldPath, !oldP.isEmpty, let newP = edit.newPath, !newP.isEmpty else {
                                throw LCBinaryPatchError.invalidArgument("macho_edits action 'change_dylib' requires 'old_path' and 'new_path'.")
                            }
                            if let err = LCMachOChangeDylibPathAtPath(targetURL.path, oldP, newP) {
                                throw LCBinaryPatchError.machOEditFailed(err)
                            }
                            descriptions.append("change_dylib(\(relDesc)): \(oldP) -> \(newP)")
                        case "ensure_rpath":
                            guard let p = edit.path, !p.isEmpty else {
                                throw LCBinaryPatchError.invalidArgument("macho_edits action 'ensure_rpath' requires 'path'.")
                            }
                            if let err = LCMachOEnsureRPathAtPath(targetURL.path, p) {
                                throw LCBinaryPatchError.machOEditFailed(err)
                            }
                            descriptions.append("ensure_rpath(\(relDesc)): \(p)")
                        case "remove_rpath":
                            guard let p = edit.path, !p.isEmpty else {
                                throw LCBinaryPatchError.invalidArgument("macho_edits action 'remove_rpath' requires 'path'.")
                            }
                            if let err = LCMachORemoveRPathAtPath(targetURL.path, p) {
                                throw LCBinaryPatchError.machOEditFailed(err)
                            }
                            descriptions.append("remove_rpath(\(relDesc)): \(p)")
                        case "strip_signature":
                            if let err = LCMachOStripCodeSignatureAtPath(targetURL.path) {
                                throw LCBinaryPatchError.machOEditFailed(err)
                            }
                            descriptions.append("strip_signature(\(relDesc))")
                        case "inject_dylib":
                            guard let p = edit.path, !p.isEmpty else {
                                throw LCBinaryPatchError.invalidArgument("macho_edits action 'inject_dylib' requires 'path'.")
                            }
                            if let err = LCMachOInjectDylibAtPath(targetURL.path, p, edit.weakLink) {
                                throw LCBinaryPatchError.machOEditFailed(err)
                            }
                            descriptions.append("inject_dylib(\(relDesc)): \(p)\(edit.weakLink ? " [weak]" : "")")
                        case "set_dylib_id":
                            guard let p = edit.path, !p.isEmpty else {
                                throw LCBinaryPatchError.invalidArgument("macho_edits action 'set_dylib_id' requires 'path'.")
                            }
                            if let err = LCMachOSetDylibIDAtPath(targetURL.path, p) {
                                throw LCBinaryPatchError.machOEditFailed(err)
                            }
                            descriptions.append("set_dylib_id(\(relDesc)): \(p)")
                        default:
                            throw LCBinaryPatchError.invalidArgument("Unsupported macho_edits action '\(edit.action)'.")
                        }
                    }
                    return descriptions
                }
            }

            // 9. Apply binary byte/preset patches grouped per target binary inside staged .app.
            var patchReports: [(relativePath: String, result: LCMachOBinaryEngine.PatchTransactionResult)] = []
            if !scopedBinaryPatches.isEmpty {
                await emitProgress(progressHandler, stage: "Patching", detail: "Applying \(scopedBinaryPatches.count) binary patch(es) to staged copy…")
                patchReports = try await lcRunOffMain { () throws -> [(String, LCMachOBinaryEngine.PatchTransactionResult)] in
                    var orderedKeys: [String] = []
                    var grouped: [String: [ScopedBinaryPatchRequest]] = [:]
                    for req in scopedBinaryPatches {
                        let key = req.binaryRelativePath ?? ""
                        if grouped[key] == nil {
                            orderedKeys.append(key)
                            grouped[key] = []
                        }
                        grouped[key]?.append(req)
                    }

                    var results: [(String, LCMachOBinaryEngine.PatchTransactionResult)] = []
                    for key in orderedKeys {
                        guard let group = grouped[key] else { continue }
                        let relPath: String? = key.isEmpty ? nil : key
                        let targetURL = try resolveBinaryInsideBundle(
                            bundleURL: session.stagedAppURL,
                            relativePath: relPath
                        )

                        // Verify any expected_uuid guards specified in this group agree.
                        let distinctUUIDs = Set(group.compactMap { $0.expectedUUID?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.map { LCMachOBinaryEngine.normalizeUUID($0) })
                        if distinctUUIDs.count > 1 {
                            throw LCBinaryPatchError.invalidArgument("Conflicting expected_uuid values specified for '\(relPath ?? targetURL.lastPathComponent)'.")
                        }
                        let groupUUID = group.compactMap { $0.expectedUUID?.trimmingCharacters(in: .whitespacesAndNewlines) }.first(where: { !$0.isEmpty })

                        let tx = try LCMachOBinaryEngine.applyPatches(
                            at: targetURL,
                            expectedUUID: groupUUID,
                            specs: group.map(\.spec),
                            dryRun: false,
                            createBackup: false
                        )
                        results.append((relPath ?? targetURL.lastPathComponent, tx))
                    }
                    return results
                }
            }

            // 10. Signing phase.
            await emitProgress(progressHandler, stage: "Signing", detail: "Finalizing code signature (\(signingMode))…")
            let signingStatusDescription = try await applySigningMode(
                signingMode,
                toStagedAppURL: session.stagedAppURL,
                bundleId: metadataDraft.bundleIdentifier,
                preservedEntitlementsXML: capturedEntitlementsXML
            )

            // 11. Package standalone IPA and move into persistent Documents/PatchedIPAs/.
            let defaultStemBase = metadataDraft.displayName.isEmpty ? snapshot.executableName : metadataDraft.displayName
            let chosenStem = (explicitOutputName?.isEmpty == false)
                ? explicitOutputName!
                : "\(defaultStemBase)_Patched"
            let cleanStem = LCPackageStagingManager.sanitizedStem(
                chosenStem.lowercased().hasSuffix(".ipa") ? String(chosenStem.dropLast(4)) : chosenStem
            )

            await emitProgress(progressHandler, stage: "Packaging", detail: "Zipping \(cleanStem).ipa…")
            let tempExportedIPAURL = try await LCPackagePatchPipeline.packageStandaloneIPA(
                stagedAppURL: session.stagedAppURL,
                outputFileName: cleanStem
            )
            let tempExportParentDir = tempExportedIPAURL.deletingLastPathComponent()
            defer { try? FileManager.default.removeItem(at: tempExportParentDir) }

            let finalArtifact = try await lcRunOffMain { () throws -> (finalURL: URL, fileSize: Int64, ipaSHA256: String, mainUUID: String?, mainSHA256: String?) in
                let fm = FileManager.default
                let outputDir = try ensurePatchedIPAsDirectory(fileManager: fm)
                let finalURL = outputDir.appendingPathComponent("\(cleanStem).ipa")
                if fm.fileExists(atPath: finalURL.path) {
                    try fm.removeItem(at: finalURL)
                }
                try fm.moveItem(at: tempExportedIPAURL, to: finalURL)

                let attrs = try fm.attributesOfItem(atPath: finalURL.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let ipaSHA = try computeStreamingSHA256(of: finalURL)

                var mainUUID: String? = nil
                var mainSHA: String? = nil
                if let mainExec = LCBoundedFileReader.resolveMachOExecutableURL(for: session.stagedAppURL) {
                    mainUUID = try? LCMachOBinaryEngine.parseMachO(at: mainExec).uuid
                    mainSHA = try? computeStreamingSHA256(of: mainExec)
                }
                return (finalURL, size, ipaSHA, mainUUID, mainSHA)
            }

            // 12. Optional immediate installation into LiveContainer.
            var installReport = "Not requested (install_to_livecontainer: false)"
            if installAfter {
                await emitProgress(progressHandler, stage: "Installing", detail: "Installing \(finalArtifact.finalURL.lastPathComponent) into LiveContainer…")
                installReport = try await installGeneratedIPA(
                    at: finalArtifact.finalURL,
                    replaceExisting: replaceExisting,
                    progressHandler: progressHandler
                )
            }

            // 13. Build detailed report.
            let totalPatchesApplied = patchReports.reduce(0) { $0 + $1.result.entries.count }
            var lines: [String] = []
            lines.append("IPA Repack & Sign Completed Successfully.")
            lines.append("- Source: \(stagedSource.sourceLabel)")
            lines.append("- Output Path: Documents/\(patchedIPAsFolderName)/\(finalArtifact.finalURL.lastPathComponent)")
            lines.append("- Full Path: \(finalArtifact.finalURL.path)")
            lines.append("- IPA Size: \(ByteCountFormatter.string(fromByteCount: finalArtifact.fileSize, countStyle: .file)) (\(finalArtifact.fileSize) bytes)")
            lines.append("- IPA SHA-256: \(finalArtifact.ipaSHA256)")
            lines.append("- Main Executable UUID: \(finalArtifact.mainUUID ?? "Unknown")")
            if let mainSHA = finalArtifact.mainSHA256 {
                lines.append("- Main Executable SHA-256: \(mainSHA)")
            }
            lines.append("- Bundle ID: \(metadataDraft.bundleIdentifier) | Version: \(metadataDraft.shortVersion) (\(metadataDraft.buildVersion))")
            lines.append("- Signing: \(signingStatusDescription)")
            lines.append("- LiveContainer Install: \(installReport)")

            lines.append("")
            lines.append("Applied Operations:")
            lines.append("- Binary Patches Applied: \(totalPatchesApplied)")
            for report in patchReports {
                for entry in report.result.entries {
                    let labelStr = entry.label.map { " [\($0)]" } ?? ""
                    let vmStr = entry.vmaddr.map { " vm=\(hex64($0))" } ?? ""
                    lines.append("  * \(report.relativePath)\(labelStr)\(vmStr) off=\(hex64(entry.sliceRelativeOffset)): \(LCMachOBinaryEngine.formatHex(entry.originalBytes)) -> \(LCMachOBinaryEngine.formatHex(entry.patchedBytes))")
                }
            }
            lines.append("- Injected Modules: \(queuedModules.count)")
            for module in queuedModules {
                let flags = [
                    module.weakLink ? "weak" : nil,
                    module.injectIntoExtensions ? "extensions" : nil,
                    module.needsElleKit ? "auto-ElleKit" : nil
                ].compactMap { $0 }.joined(separator: ", ")
                lines.append("  * \(module.displayName) (\(module.kind.badgeText), \(module.payloadCount) payload(s)\(flags.isEmpty ? "" : ", \(flags)"))")
            }
            if !removedLabels.isEmpty {
                lines.append("- Removed Components (\(removedLabels.count)): \(removedLabels.joined(separator: ", "))")
            }
            if !appliedMachOEdits.isEmpty {
                lines.append("- Mach-O Load-Command Edits (\(appliedMachOEdits.count)):")
                for editDesc in appliedMachOEdits {
                    lines.append("  * \(editDesc)")
                }
            }
            if !metadataChanges.isEmpty {
                lines.append("- Metadata Overrides: \(metadataChanges.joined(separator: ", "))")
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n")))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Tool 4: patched_ipas_list

    static func executePatchedIPAsList(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let deleteFilename = args["delete_filename"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let confirm = args["confirm"]?.boolValue ?? false

        do {
            if !deleteFilename.isEmpty {
                guard confirm else {
                    return LCAgentToolExecutionOutcome(
                        content: "Refusing to delete 'Documents/\(patchedIPAsFolderName)/\(deleteFilename)' without confirm: true.",
                        isError: true
                    )
                }
                let resultMessage = try await lcRunOffMain { () throws -> String in
                    let fm = FileManager.default
                    let dir = LCPath.docPath.appendingPathComponent(patchedIPAsFolderName, isDirectory: true)
                    let fileURL = try resolveSafeSingleFileInsideDirectory(rootURL: dir, filename: deleteFilename)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
                        throw LCBinaryPatchError.fileNotFound("Patched IPA '\(deleteFilename)' was not found in Documents/\(patchedIPAsFolderName)/.")
                    }
                    try fm.removeItem(at: fileURL)
                    let remaining = listPatchedIPAEntries(in: dir, fileManager: fm).count
                    return "Deleted Documents/\(patchedIPAsFolderName)/\(deleteFilename). Remaining patched IPA(s): \(remaining)."
                }
                return LCAgentToolExecutionOutcome(content: resultMessage)
            }

            let listing = try await lcRunOffMain { () throws -> String in
                let fm = FileManager.default
                let dir = LCPath.docPath.appendingPathComponent(patchedIPAsFolderName, isDirectory: true)
                let entries = listPatchedIPAEntries(in: dir, fileManager: fm)
                if entries.isEmpty {
                    return "No patched IPAs found in Documents/\(patchedIPAsFolderName)/. Use ipa_repack_and_sign to generate a patched IPA."
                }
                let iso = ISO8601DateFormatter()
                var lines: [String] = ["Patched IPAs in Documents/\(patchedIPAsFolderName)/ (\(entries.count)):"]
                for entry in entries {
                    let sizeStr = ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file)
                    let dateStr = entry.modifiedAt.map { iso.string(from: $0) } ?? "unknown"
                    lines.append("- \(entry.name) | size=\(sizeStr) (\(entry.size) B) | modified=\(dateStr) | path=Documents/\(patchedIPAsFolderName)/\(entry.name) | fullPath=\(entry.url.path)")
                }
                return lines.joined(separator: "\n")
            }
            return LCAgentToolExecutionOutcome(content: truncateOutput(listing))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Signing & Installation Helpers

    static func fixupAndResignPatchedTarget(_ target: ResolvedMutableTarget) async throws -> String {
        let binaryPath = target.binaryURL.path
        await lcRunOffMainNoThrow {
            binaryPath.withCString { LCFixMachOCodeSignatureForSigning($0) }
        }

        if let installed = target.installedApp {
            let hasCert = LCUtils.certificateData() != nil && LCSharedUtils.certificatePassword() != nil
            guard hasCert else {
                return "LCFixMachOCodeSignatureForSigning applied; LiveContainer certificate not configured so app.forceResign() was skipped."
            }
            try await resignInstalledApp(bundleId: installed.bundleId, relativeBundlePath: installed.relativeBundlePath)
            return "Re-signed installed app via app.forceResign()."
        }

        let hasCert = LCUtils.certificateData() != nil && LCSharedUtils.certificatePassword() != nil
        guard hasCert else {
            return "LCFixMachOCodeSignatureForSigning applied; no LiveContainer signing certificate configured so certificate signing was skipped."
        }

        if let appBundleURL = target.appBundleURL {
            try await signAppBundleWithLiveContainerCert(at: appBundleURL)
            return "Re-signed .app bundle via LCUtils.signAppBundle(with:)."
        }

        try await signSingleMachOFileWithLiveContainerCert(at: target.binaryURL)
        return "Re-signed Mach-O binary via LCUtils.signFiles(with:)."
    }

    private static func applySigningMode(
        _ signingMode: String,
        toStagedAppURL stagedAppURL: URL,
        bundleId: String,
        preservedEntitlementsXML: String?
    ) async throws -> String {
        switch signingMode {
        case "unsigned":
            try await lcRunOffMain {
                let fm = FileManager.default
                if let enumerator = fm.enumerator(at: stagedAppURL, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
                    var toDelete: [URL] = []
                    for case let itemURL as URL in enumerator {
                        let name = itemURL.lastPathComponent
                        if name == "_CodeSignature" || name == "embedded.mobileprovision" || name.hasPrefix("SignedBy") {
                            toDelete.append(itemURL)
                            enumerator.skipDescendants()
                        }
                    }
                    for url in toDelete {
                        try? fm.removeItem(at: url)
                    }
                }
                let targets = LCMachOParser.listBundleTargets(bundleURL: stagedAppURL)
                for item in targets {
                    _ = LCMachOStripCodeSignatureAtPath(item.executableURL.path)
                }
                LCPatchAppBundleFixupARM64eSlice(stagedAppURL)
            }
            return "unsigned (signatures stripped + ARM64e fixup; ready for sideloading)"

        case "livecontainer_cert":
            guard LCUtils.certificateData() != nil && LCSharedUtils.certificatePassword() != nil else {
                throw LCBinaryPatchError.signingFailed("LiveContainer signing certificate or password is not configured.")
            }
            try await lcRunOffMain {
                LCPatchAppBundleFixupARM64eSlice(stagedAppURL)
                let targets = LCMachOParser.listBundleTargets(bundleURL: stagedAppURL)
                for item in targets {
                    item.executableURL.path.withCString { LCFixMachOCodeSignatureForSigning($0) }
                }
            }
            try await signAppBundleWithLiveContainerCert(at: stagedAppURL)
            return "livecontainer_cert (signed all nested Mach-Os with imported LiveContainer certificate)"

        case "adhoc":
            try await lcRunOffMain {
                guard let mainExecURL = LCBoundedFileReader.resolveMachOExecutableURL(for: stagedAppURL) else {
                    throw LCBinaryPatchError.fileNotFound("Unable to locate main executable inside staged app bundle for ad-hoc signing.")
                }
                LCPatchAppBundleFixupARM64eSlice(stagedAppURL)
                mainExecURL.path.withCString { LCFixMachOCodeSignatureForSigning($0) }

                let defaultEntitlementsXML = """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0">
                <dict/>
                </plist>
                """
                let xmlString = (preservedEntitlementsXML?.isEmpty == false) ? preservedEntitlementsXML! : defaultEntitlementsXML
                guard let entitlementData = xmlString.data(using: .utf8) else {
                    throw LCBinaryPatchError.signingFailed("Failed to encode entitlements XML for ad-hoc signing.")
                }
                guard invokeSecuritySignerAdhocSign(at: mainExecURL, bundleId: bundleId, entitlementData: entitlementData) else {
                    throw LCBinaryPatchError.signingFailed("SecuritySigner.adhocSignMachOAtPath failed for \(mainExecURL.lastPathComponent).")
                }
            }
            return "adhoc (ad-hoc signed main executable via SecuritySigner)"

        default:
            throw LCBinaryPatchError.invalidArgument("Unsupported signing_mode '\(signingMode)'.")
        }
    }

    private static func signAppBundleWithLiveContainerCert(at appBundleURL: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = LCUtils.signAppBundle(with: appBundleURL) { success, error in
                if success {
                    continuation.resume()
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(throwing: LCBinaryPatchError.signingFailed("LCUtils.signAppBundle failed with an unknown error."))
                }
            }
        }
    }

    private static func signSingleMachOFileWithLiveContainerCert(at fileURL: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            _ = LCUtils.signFiles(with: [fileURL]) { success, error in
                if success {
                    continuation.resume()
                } else if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(throwing: LCBinaryPatchError.signingFailed("LCUtils.signFiles failed with an unknown error."))
                }
            }
        }
    }

    /// Calls `+[SecuritySigner adhocSignMachOAtPath:bundleId:entitlementData:]` via ObjC runtime
    /// so `CodeSigner.h` does not need to be exposed in `LiveContainerSwiftUI-Bridging-Header.h`.
    private static func invokeSecuritySignerAdhocSign(
        at fileURL: URL,
        bundleId: String,
        entitlementData: Data
    ) -> Bool {
        guard let signerClass: AnyClass = NSClassFromString("SecuritySigner") else {
            return false
        }
        let selector = NSSelectorFromString("adhocSignMachOAtPath:bundleId:entitlementData:")
        guard let method = class_getClassMethod(signerClass, selector) else {
            return false
        }
        typealias AdhocSignIMP = @convention(c) (AnyObject, Selector, NSURL, NSString?, NSData) -> ObjCBool
        let imp = method_getImplementation(method)
        let fn = unsafeBitCast(imp, to: AdhocSignIMP.self)
        return fn(signerClass as AnyObject, selector, fileURL as NSURL, bundleId as NSString, entitlementData as NSData).boolValue
    }

    @MainActor
    private static func installGeneratedIPA(
        at ipaURL: URL,
        replaceExisting: Bool = true,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> String {
        let chooser: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)?
        if replaceExisting {
            chooser = nil
        } else {
            chooser = { @MainActor options in
                options.first(where: { !$0.isReplace })
            }
        }
        let outcome = try await LCAppInstaller.installIPA(
            at: ipaURL,
            chooseAppToReplace: chooser,
            progressHandler: { _, stage in
                progressHandler?("Installing", stage)
            }
        )
        if let installed = outcome.installedApp {
            let warn = outcome.warningMessage.map { " (warning: \($0))" } ?? ""
            return "Installed '\(installed.displayName)' (\(installed.bundleIdentifier))\(warn)"
        }
        if let warning = outcome.warningMessage {
            return "Install completed with notice: \(warning)"
        }
        return "Install finished."
    }

    // MARK: - PatchedIPAs Directory Helpers

    private struct PatchedIPAEntry: Sendable {
        let name: String
        let url: URL
        let size: Int64
        let modifiedAt: Date?
    }

    private static func ensurePatchedIPAsDirectory(fileManager fm: FileManager = .default) throws -> URL {
        let dir = LCPath.docPath.appendingPathComponent(patchedIPAsFolderName, isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dir.path, isDirectory: &isDir), !isDir.boolValue {
            try fm.removeItem(at: dir)
        }
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func listPatchedIPAEntries(in dir: URL, fileManager fm: FileManager) -> [PatchedIPAEntry] {
        guard fm.fileExists(atPath: dir.path),
              let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else {
            return []
        }

        var entries: [PatchedIPAEntry] = []
        for url in items {
            let ext = url.pathExtension.lowercased()
            guard ext == "ipa" || ext == "tipa" else { continue }
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true else {
                continue
            }
            entries.append(PatchedIPAEntry(
                name: url.lastPathComponent,
                url: url,
                size: Int64(vals.fileSize ?? 0),
                modifiedAt: vals.contentModificationDate
            ))
        }

        return entries.sorted { lhs, rhs in
            let lDate = lhs.modifiedAt ?? .distantPast
            let rDate = rhs.modifiedAt ?? .distantPast
            if lDate != rDate {
                return lDate > rDate
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
}
