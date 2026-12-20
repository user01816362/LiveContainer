//
//  LCAgentBinaryPatchTools+InspectAndPatch.swift
//  LiveContainerSwiftUI
//
//  Mach-O inspection (`binary_inspect_macho`) and atomic binary patching
//  with revision/backup rollback (`binary_patch_macho`).
//

import Darwin
import Foundation

extension LCAgentBinaryPatchTools {
    // MARK: - Tool 1: binary_inspect_macho

    static func executeBinaryInspectMachO(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let target = try await resolveInspectableBinaryTarget(args: args, progressHandler: progressHandler)
            defer { target.cleanup() }

            let requestedVMAddr: UInt64?
            if isPresentArgument(args["vmaddr"]), let rawVM = args["vmaddr"] {
                requestedVMAddr = try parseFlexibleAddress(rawVM, fieldName: "vmaddr", defaultHex: true)
            } else {
                requestedVMAddr = nil
            }

            let requestedFileOffset: UInt64?
            if isPresentArgument(args["file_offset"]), let rawOff = args["file_offset"] {
                requestedFileOffset = try parseFlexibleAddress(rawOff, fieldName: "file_offset", defaultHex: false)
            } else {
                requestedFileOffset = nil
            }

            if requestedVMAddr != nil && requestedFileOffset != nil {
                return LCAgentToolExecutionOutcome(
                    content: "Specify either 'vmaddr' or 'file_offset', not both.",
                    isError: true
                )
            }

            let dumpLength = min(max(1, args["length"]?.intValue ?? defaultInspectBytes), maxInspectBytes)

            let patternBytes: [UInt8?]?
            if let rawFind = args["find_hex"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawFind.isEmpty {
                patternBytes = try LCMachOBinaryEngine.parseHexPattern(rawFind)
            } else {
                patternBytes = nil
            }

            await emitProgress(progressHandler, stage: "Inspecting", detail: "Parsing Mach-O headers for \(target.binaryURL.lastPathComponent)…")

            let report = try await lcRunOffMain { () throws -> String in
                let info = try LCMachOBinaryEngine.parseMachO(at: target.binaryURL)
                let sha256 = try computeStreamingSHA256(of: target.binaryURL)
                let isSignedOnDisk = target.binaryURL.path.withCString { checkCodeSignature($0) }

                var lines: [String] = []
                lines.append("Mach-O Inspection: \(target.displayLabel)")
                lines.append("- Binary: \(target.binaryURL.lastPathComponent)")
                if let rel = target.binaryRelativePath {
                    lines.append("- Bundle Relative Path: \(rel)")
                }
                lines.append("- File Size: \(ByteCountFormatter.string(fromByteCount: Int64(min(info.fileSize, UInt64(Int64.max))), countStyle: .file)) (\(info.fileSize) bytes)")
                lines.append("- SHA-256: \(sha256)")
                lines.append("- Container: \(info.isFat ? "FAT/Universal (\(info.fatSlices.count) slice(s))" : "Thin 64-bit Mach-O")")
                lines.append("- Selected Slice: \(info.architectureName) | slice_offset=\(hex64(info.sliceOffset)) | slice_size=\(hex64(info.sliceSize)) (\(info.sliceSize) bytes)")
                if info.isFat {
                    let sliceDesc = info.fatSlices.map { slice in
                        "\(slice.architectureName)@\(hex64(slice.offset))(\(hex64(slice.size)))"
                    }.joined(separator: ", ")
                    lines.append("- All FAT Slices: \(sliceDesc)")
                }
                lines.append("- File Type: \(info.fileTypeName) | Flags: \(hex32(info.flags)) | Load Commands: \(info.ncmds) (\(info.sizeofcmds) bytes)")
                lines.append("- LC_UUID: \(info.uuid ?? "None")")

                if let enc = info.encryptionInfo {
                    if enc.cryptid != 0 {
                        lines.append("- Encryption: ENCRYPTED (FairPlay cryptid=\(enc.cryptid), range=\(hex64(enc.cryptoff))..<\(hex64(enc.cryptoff + enc.cryptsize)))")
                        lines.append("  WARNING: FairPlay encrypted binary (cryptid != 0) — decrypted code cannot be inspected or patched directly.")
                    } else {
                        lines.append("- Encryption: Decrypted (cryptid=0, range=\(hex64(enc.cryptoff))..<\(hex64(enc.cryptoff + enc.cryptsize)))")
                    }
                } else {
                    lines.append("- Encryption: None (no LC_ENCRYPTION_INFO_64 — unencrypted)")
                }

                if let sig = info.codeSignature {
                    lines.append("- LC_CODE_SIGNATURE: offset=\(hex64(sig.dataoff)), size=\(sig.datasize) bytes | checkCodeSignature=\(isSignedOnDisk ? "valid/present" : "invalid/unsigned")")
                } else {
                    lines.append("- LC_CODE_SIGNATURE: None (unsigned)")
                }
                if let entryOff = info.mainEntryOffset {
                    let entryVM = info.fileOffsetToVMAddr(entryOff)
                    let vmStr = entryVM.map { " (vmaddr \(hex64($0)))" } ?? ""
                    lines.append("- LC_MAIN Entry: slice_offset=\(hex64(entryOff))\(vmStr)")
                }

                // Segments & key sections
                lines.append("")
                lines.append("Segments (\(info.segments.count)):")
                for seg in info.segments {
                    let prot = "\(formatProt(seg.initprot))/\(formatProt(seg.maxprot))"
                    lines.append("  \(seg.name.padding(toLength: 16, withPad: " ", startingAt: 0)) vm=\(hex64(seg.vmaddr))..<\(hex64(seg.vmaddr &+ seg.vmsize)) file=\(hex64(seg.fileoff))..<\(hex64(seg.fileoff &+ seg.filesize)) prot=\(prot) sects=\(seg.sections.count)")
                    if seg.name == "__TEXT" {
                        for sect in seg.sections.prefix(12) {
                            lines.append("    .\(sect.sectname.padding(toLength: 16, withPad: " ", startingAt: 0)) vm=\(hex64(sect.addr)) size=\(hex64(sect.size)) fileoff=\(hex64(UInt64(sect.offset)))")
                        }
                        if seg.sections.count > 12 {
                            lines.append("    … (\(seg.sections.count - 12) more __TEXT sections)")
                        }
                    }
                }

                // RPaths
                if !info.rpaths.isEmpty {
                    lines.append("")
                    lines.append("LC_RPATH (\(info.rpaths.count)):")
                    for rp in info.rpaths {
                        lines.append("  - \(rp)")
                    }
                }

                // Dylibs (non-system first, then count of system dylibs)
                let nonSystemDylibs = info.dylibs.filter { !$0.path.hasPrefix("/System/Library/") && !$0.path.hasPrefix("/usr/lib/") }
                let systemDylibCount = info.dylibs.count - nonSystemDylibs.count
                lines.append("")
                lines.append("Linked Dylibs: \(info.dylibs.count) total (\(nonSystemDylibs.count) non-system, \(systemDylibCount) system)")
                if let idDylib = info.dylibID {
                    lines.append("  [ID] \(idDylib)")
                }
                for dep in nonSystemDylibs.prefix(40) {
                    lines.append("  [\(dep.kind)] \(dep.path)")
                }
                if nonSystemDylibs.count > 40 {
                    lines.append("  … (\(nonSystemDylibs.count - 40) more non-system dylibs omitted)")
                }

                // Byte Inspection at requested vmaddr or file_offset
                if let vmaddr = requestedVMAddr {
                    let loc = try info.translateVMAddr(vmaddr)
                    let reader = try LCBoundedFileReader(url: target.binaryURL)
                    let sliceEnd = info.sliceOffset &+ info.sliceSize
                    let available = sliceEnd > loc.absoluteFileOffset ? Int(min(UInt64(dumpLength), sliceEnd - loc.absoluteFileOffset)) : 0
                    guard available > 0 else {
                        throw LCBinaryPatchError.outOfBounds("No readable bytes available at vmaddr \(hex64(vmaddr)).")
                    }
                    let data = try reader.readData(offset: loc.absoluteFileOffset, count: available)
                    lines.append("")
                    lines.append(formatByteInspection(
                        title: "Bytes at vmaddr \(hex64(vmaddr))",
                        data: data,
                        baseVMAddr: vmaddr,
                        sliceOffset: loc.sliceRelativeOffset,
                        absoluteFileOffset: loc.absoluteFileOffset,
                        segmentName: loc.segmentName,
                        sectionName: loc.sectionName,
                        isEncrypted: info.isEncrypted
                    ))
                } else if let rawOffset = requestedFileOffset {
                    let loc = try info.resolveInputFileOffset(rawOffset)
                    let reader = try LCBoundedFileReader(url: target.binaryURL)
                    let sliceEnd = info.sliceOffset &+ info.sliceSize
                    let available = sliceEnd > loc.absoluteFileOffset ? Int(min(UInt64(dumpLength), sliceEnd - loc.absoluteFileOffset)) : 0
                    guard available > 0 else {
                        throw LCBinaryPatchError.outOfBounds("No readable bytes available at offset \(hex64(rawOffset)).")
                    }
                    let data = try reader.readData(offset: loc.absoluteFileOffset, count: available)
                    let note = loc.interpretedAsAbsoluteFatOffset ? " (interpreted as absolute FAT file offset)" : ""
                    lines.append("")
                    lines.append(formatByteInspection(
                        title: "Bytes at offset \(hex64(rawOffset))\(note)",
                        data: data,
                        baseVMAddr: loc.vmaddr,
                        sliceOffset: loc.sliceRelativeOffset,
                        absoluteFileOffset: loc.absoluteFileOffset,
                        segmentName: loc.segmentName,
                        sectionName: loc.sectionName,
                        isEncrypted: info.isEncrypted
                    ))
                }

                // Hex pattern search inside __TEXT (supports optional '??' wildcards)
                if let pattern = patternBytes {
                    let searchResult = try LCMachOBinaryEngine.searchHexPatternInText(
                        at: target.binaryURL,
                        info: info,
                        pattern: pattern,
                        maxMatches: maxPatternMatches,
                        chunkSize: searchChunkSize
                    )
                    lines.append("")
                    let patHex = LCMachOBinaryEngine.formatHexPattern(pattern)
                    lines.append("__TEXT Pattern Search for '\(patHex)' (\(pattern.count) byte(s)): \(searchResult.matches.count) match(es)\(searchResult.reachedCap ? " (capped at \(maxPatternMatches))" : "")")
                    if info.isEncrypted {
                        lines.append("  NOTE: Binary has cryptid != 0; matches reflect raw ciphertext bytes on disk.")
                    }
                    if searchResult.matches.isEmpty {
                        lines.append("  (no matches found in __TEXT)")
                    } else {
                        for (idx, match) in searchResult.matches.enumerated() {
                            let sectLabel = match.sectionName.map { " [\($0)]" } ?? ""
                            let previewHex = LCMachOBinaryEngine.formatHex(match.previewBytes)
                            let insnNote: String
                            if match.previewBytes.count >= 4 {
                                let word = readLE32(match.previewBytes, at: 0)
                                insnNote = " | \(LCMachOBinaryEngine.disassembleARM64Instruction(word, pc: match.vmaddr))"
                            } else {
                                insnNote = ""
                            }
                            lines.append("  \(idx + 1). vmaddr=\(hex64(match.vmaddr)) slice_off=\(hex64(match.sliceRelativeOffset)) file_off=\(hex64(match.absoluteFileOffset))\(sectLabel) | \(previewHex)\(insnNote)")
                        }
                    }
                }

                return lines.joined(separator: "\n")
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(report))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    // MARK: - Tool 2: binary_patch_macho

    static func executeBinaryPatchMachO(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let dryRun = args["dry_run"]?.boolValue ?? false
        let resign = args["resign"]?.boolValue ?? true
        let revertBackup = args["revert_backup"]?.boolValue ?? false
        let confirm = args["confirm"]?.boolValue ?? false
        let expectedUUID = args["expected_uuid"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let txLabel = args["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAction = args["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let action: String
        if !rawAction.isEmpty {
            action = rawAction
        } else if revertBackup {
            action = "revert_to_stock"
        } else {
            action = "patch"
        }

        guard ["patch", "revert_to_stock", "list_revisions", "revert_revision"].contains(action) else {
            return LCAgentToolExecutionOutcome(
                content: "Invalid action '\(action)'. Allowed values: 'patch', 'revert_to_stock', 'list_revisions', 'revert_revision'.",
                isError: true
            )
        }

        do {
            let target = try await resolvePatchableBinaryTarget(args: args)

            if action == "list_revisions" {
                return try await executeListPatchRevisions(target: target)
            }

            // Guard in-place mutation of an installed LiveContainer app.
            if target.installedApp != nil && !dryRun {
                guard confirm else {
                    return LCAgentToolExecutionOutcome(
                        content: "Refusing to mutate installed app '\(target.displayLabel)' in-place without confirm: true. Run with dry_run: true first to verify offsets/bytes, pass confirm: true to apply in-place (with automatic .lc_patch_backup), or use ipa_repack_and_sign to build a patched IPA copy without modifying the installed app.",
                        isError: true
                    )
                }
                if let installed = target.installedApp {
                    try await validateInstalledAppReadyForMutation(bundleId: installed.bundleId, relativeBundlePath: installed.relativeBundlePath)
                }
            }

            if action == "revert_to_stock" {
                return try await executeRevertBackup(
                    target: target,
                    dryRun: dryRun,
                    resign: resign,
                    progressHandler: progressHandler
                )
            }

            if action == "revert_revision" {
                guard let revID = args["revision_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !revID.isEmpty else {
                    return LCAgentToolExecutionOutcome(
                        content: "action 'revert_revision' requires a non-empty 'revision_id'. Run with action: 'list_revisions' to view available revisions.",
                        isError: true
                    )
                }
                return try await executeRevertRevision(
                    target: target,
                    revisionID: revID,
                    expectedUUID: (expectedUUID?.isEmpty == false) ? expectedUUID : nil,
                    dryRun: dryRun,
                    resign: resign,
                    progressHandler: progressHandler
                )
            }

            guard let rawPatches = args["patches"]?.arrayValue, !rawPatches.isEmpty else {
                return LCAgentToolExecutionOutcome(
                    content: "Missing required non-empty 'patches' array (or pass action: 'list_revisions' / 'revert_revision' / 'revert_to_stock').",
                    isError: true
                )
            }

            let patchSpecs = try parsePatchSpecs(from: rawPatches)

            await emitProgress(
                progressHandler,
                stage: dryRun ? "Validating" : "Patching",
                detail: "\(dryRun ? "Validating" : "Applying") \(patchSpecs.count) patch(es) on \(target.binaryURL.lastPathComponent)…"
            )

            let (result, recordedRevision) = try await lcRunOffMain { () throws -> (LCMachOBinaryEngine.PatchTransactionResult, LCMachOPatchRevision?) in
                let tx = try LCMachOBinaryEngine.applyPatches(
                    at: target.binaryURL,
                    expectedUUID: (expectedUUID?.isEmpty == false) ? expectedUUID : nil,
                    specs: patchSpecs,
                    dryRun: dryRun,
                    createBackup: !dryRun
                )
                var revision: LCMachOPatchRevision? = nil
                if !dryRun, let afterSHA = tx.afterSHA256 {
                    let historyEntries = tx.entries.map { entry in
                        LCMachOPatchHistoryEntry(
                            label: entry.label,
                            vmaddr: entry.vmaddr,
                            sliceRelativeOffset: entry.sliceRelativeOffset,
                            fileOffset: entry.absoluteFileOffset,
                            sectionName: entry.sectionName,
                            beforeHex: LCMachOBinaryEngine.formatHex(entry.originalBytes),
                            afterHex: LCMachOBinaryEngine.formatHex(entry.patchedBytes),
                            asmSource: entry.asmSource,
                            beforeDisassembly: LCMachOBinaryEngine.summarizeARM64Bytes(entry.originalBytes, baseVMAddr: entry.vmaddr),
                            afterDisassembly: LCMachOBinaryEngine.summarizeARM64Bytes(entry.patchedBytes, baseVMAddr: entry.vmaddr)
                        )
                    }
                    revision = try? LCMachOPatchHistoryStore.recordRevision(
                        for: target.binaryURL,
                        uuid: tx.uuid,
                        architectureName: tx.architectureName,
                        beforeSHA256: tx.beforeSHA256,
                        afterSHA256: afterSHA,
                        label: (txLabel?.isEmpty == false) ? txLabel : nil,
                        entries: historyEntries
                    )
                }
                return (tx, revision)
            }

            var resignSummary = "Skipped (dry_run: true)"
            if !dryRun {
                if resign {
                    await emitProgress(progressHandler, stage: "Signing", detail: "Fixing code signature & re-signing \(target.displayLabel)…")
                    resignSummary = try await fixupAndResignPatchedTarget(target)
                } else {
                    await lcRunOffMainNoThrow {
                        target.binaryURL.path.withCString { LCFixMachOCodeSignatureForSigning($0) }
                    }
                    resignSummary = "Skipped (resign: false; LCFixMachOCodeSignatureForSigning applied)"
                }
            }

            var lines: [String] = []
            lines.append(dryRun ? "DRY RUN PASSED — Zero bytes modified on disk." : "Mach-O Patch Applied & Verified Atomically.")
            lines.append("- Target: \(target.displayLabel)")
            lines.append("- Binary: \(target.binaryURL.path)")
            lines.append("- Architecture: \(result.architectureName)\(result.isFat ? " (FAT slice_offset=\(hex64(result.sliceOffset)))" : "")")
            lines.append("- LC_UUID: \(result.uuid ?? "None")")
            lines.append("- Encryption: Decrypted (cryptid=0)")
            lines.append("- SHA-256 Before: \(result.beforeSHA256)")
            if let afterSHA = result.afterSHA256 {
                lines.append("- SHA-256 After:  \(afterSHA)")
            }
            if let rev = recordedRevision {
                lines.append("- Patch Revision ID: \(rev.id) (saved to .lc_patch_history; revert individually with action: 'revert_revision', revision_id: '\(rev.id)')")
            }
            if let backupURL = result.backupURL {
                lines.append("- Stock Backup: \(backupURL.path) (\(result.createdNewBackup ? "created now" : "preserved existing stock backup"))")
            }
            lines.append("- Re-sign Status: \(resignSummary)")
            lines.append("")
            lines.append("Patch Diff Table (\(result.entries.count) patch(es)):")
            for (idx, entry) in result.entries.enumerated() {
                let labelStr = entry.label.map { " [\($0)]" } ?? ""
                let vmStr = entry.vmaddr.map { " vmaddr=\(hex64($0))" } ?? ""
                let sectStr = entry.sectionName.map { " (\($0))" } ?? ""
                lines.append("  \(idx + 1).\(labelStr) slice_off=\(hex64(entry.sliceRelativeOffset)) file_off=\(hex64(entry.absoluteFileOffset))\(vmStr)\(sectStr)")
                if let asm = entry.asmSource {
                    lines.append("     ASM:    \(asm)")
                }
                lines.append("     Before: \(LCMachOBinaryEngine.formatHex(entry.originalBytes))  | \(LCMachOBinaryEngine.summarizeARM64Bytes(entry.originalBytes, baseVMAddr: entry.vmaddr))")
                lines.append("     After:  \(LCMachOBinaryEngine.formatHex(entry.patchedBytes))  | \(LCMachOBinaryEngine.summarizeARM64Bytes(entry.patchedBytes, baseVMAddr: entry.vmaddr))")
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n")))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private static func executeListPatchRevisions(
        target: ResolvedMutableTarget
    ) async throws -> LCAgentToolExecutionOutcome {
        let report = try await lcRunOffMain { () throws -> String in
            let info = try? LCMachOBinaryEngine.parseMachO(at: target.binaryURL)
            let revisions = LCMachOPatchHistoryStore.listRevisions(for: target.binaryURL, uuid: info?.uuid)
            let hasBackup = LCMachOBinaryEngine.findExistingBackupURL(for: target.binaryURL) != nil
            let currentSHA = try computeStreamingSHA256(of: target.binaryURL)

            var lines: [String] = []
            lines.append("Mach-O Patch History: \(target.displayLabel)")
            lines.append("- Binary: \(target.binaryURL.path)")
            lines.append("- LC_UUID: \(info?.uuid ?? "Unknown")")
            lines.append("- Current SHA-256: \(currentSHA)")
            lines.append("- Stock Backup (.lc_patch_backup): \(hasBackup ? "Present" : "None")")
            lines.append("- Recorded Revisions: \(revisions.count)")
            lines.append("")

            if revisions.isEmpty {
                lines.append("(no patch revisions recorded in .lc_patch_history/)")
            } else {
                let iso = ISO8601DateFormatter()
                for (idx, rev) in revisions.enumerated() {
                    let status = rev.isReverted ? "REVERTED" : "ACTIVE"
                    let labelStr = rev.label.map { " — \($0)" } ?? ""
                    lines.append("\(idx + 1). [\(status)] Revision \(rev.id)\(labelStr)")
                    lines.append("   Time: \(iso.string(from: rev.timestamp)) | Arch: \(rev.architectureName) | Entries: \(rev.entries.count)")
                    lines.append("   SHA-256: \(rev.beforeSHA256.prefix(16))… -> \(rev.afterSHA256.prefix(16))…")
                    for (eIdx, e) in rev.entries.prefix(10).enumerated() {
                        let eLabel = e.label.map { " [\($0)]" } ?? ""
                        let addrStr = e.vmaddr.map { "vmaddr=\(hex64($0))" } ?? "file_off=\(hex64(e.fileOffset))"
                        lines.append("     \(eIdx + 1).\(eLabel) \(addrStr): \(e.beforeHex) -> \(e.afterHex)")
                    }
                    if rev.entries.count > 10 {
                        lines.append("     … (\(rev.entries.count - 10) more entry/entries)")
                    }
                }
            }
            return lines.joined(separator: "\n")
        }
        return LCAgentToolExecutionOutcome(content: truncateOutput(report))
    }

    private static func executeRevertRevision(
        target: ResolvedMutableTarget,
        revisionID: String,
        expectedUUID: String?,
        dryRun: Bool,
        resign: Bool,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> LCAgentToolExecutionOutcome {
        await emitProgress(
            progressHandler,
            stage: dryRun ? "Validating Revert" : "Reverting Revision",
            detail: "\(dryRun ? "Validating" : "Reverting") patch revision \(revisionID) on \(target.binaryURL.lastPathComponent)…"
        )

        let (revision, tx) = try await lcRunOffMain { () throws -> (LCMachOPatchRevision, LCMachOBinaryEngine.PatchTransactionResult) in
            let info = try LCMachOBinaryEngine.parseMachO(at: target.binaryURL)
            guard let rev = LCMachOPatchHistoryStore.findRevision(id: revisionID, for: target.binaryURL, uuid: info.uuid) else {
                throw LCBinaryPatchError.fileNotFound("Patch revision '\(revisionID)' not found in .lc_patch_history/.")
            }
            if rev.isReverted {
                throw LCBinaryPatchError.invalidArgument("Patch revision '\(rev.id)' was already reverted.")
            }
            guard !rev.entries.isEmpty else {
                throw LCBinaryPatchError.invalidArgument("Patch revision '\(rev.id)' contains no patch entries to revert.")
            }

            // Build inverse patches verifying current bytes match `afterHex` before restoring `beforeHex`.
            let inverseSpecs: [LCMachOBinaryEngine.PatchSpec] = try rev.entries.map { entry in
                let addr: LCMachOBinaryEngine.PatchAddress = entry.vmaddr.map { .vmaddr($0) }
                    ?? .fileOffset(entry.sliceRelativeOffset)
                let expectedCurrent = try LCMachOBinaryEngine.parseHexBytes(entry.afterHex)
                let restoreBytes = try LCMachOBinaryEngine.parseHexBytes(entry.beforeHex)
                return LCMachOBinaryEngine.PatchSpec(
                    label: entry.label.map { "Revert: \($0)" } ?? "Revert \(rev.id)",
                    address: addr,
                    expectedBytes: expectedCurrent,
                    patchBytes: restoreBytes
                )
            }

            let effectiveUUID = expectedUUID ?? rev.binaryUUID
            let result = try LCMachOBinaryEngine.applyPatches(
                at: target.binaryURL,
                expectedUUID: effectiveUUID,
                specs: inverseSpecs,
                dryRun: dryRun,
                createBackup: false
            )

            if !dryRun {
                try? LCMachOPatchHistoryStore.markRevisionReverted(
                    rev,
                    for: target.binaryURL,
                    uuid: info.uuid,
                    afterRevertSHA256: result.afterSHA256
                )
            }
            return (rev, result)
        }

        var resignSummary = "Skipped (dry_run: true)"
        if !dryRun {
            if resign {
                await emitProgress(progressHandler, stage: "Signing", detail: "Re-signing after reverting revision \(revision.id)…")
                resignSummary = try await fixupAndResignPatchedTarget(target)
            } else {
                await lcRunOffMainNoThrow {
                    target.binaryURL.path.withCString { LCFixMachOCodeSignatureForSigning($0) }
                }
                resignSummary = "Skipped (resign: false; LCFixMachOCodeSignatureForSigning applied)"
            }
        }

        var lines: [String] = []
        lines.append(dryRun ? "DRY RUN PASSED — Revision \(revision.id) can be reverted cleanly." : "Reverted Patch Revision \(revision.id) Cleanly.")
        lines.append("- Target: \(target.displayLabel)")
        lines.append("- Binary: \(target.binaryURL.path)")
        if let lbl = revision.label {
            lines.append("- Original Label: \(lbl)")
        }
        lines.append("- SHA-256 Before Revert: \(tx.beforeSHA256)")
        if let afterSHA = tx.afterSHA256 {
            lines.append("- SHA-256 After Revert:  \(afterSHA)")
        }
        lines.append("- Re-sign Status: \(resignSummary)")
        lines.append("")
        lines.append("Reverted Entries (\(tx.entries.count)):")
        for (idx, entry) in tx.entries.enumerated() {
            let vmStr = entry.vmaddr.map { " vmaddr=\(hex64($0))" } ?? ""
            lines.append("  \(idx + 1). slice_off=\(hex64(entry.sliceRelativeOffset))\(vmStr): \(LCMachOBinaryEngine.formatHex(entry.originalBytes)) -> \(LCMachOBinaryEngine.formatHex(entry.patchedBytes))")
        }

        return LCAgentToolExecutionOutcome(content: truncateOutput(lines.joined(separator: "\n")))
    }

    private static func executeRevertBackup(
        target: ResolvedMutableTarget,
        dryRun: Bool,
        resign: Bool,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> LCAgentToolExecutionOutcome {
        let backupInfo = try await lcRunOffMain { () throws -> (backupURL: URL, currentSHA: String, backupSHA: String) in
            guard let backupURL = LCMachOBinaryEngine.findExistingBackupURL(for: target.binaryURL) else {
                throw LCBinaryPatchError.backupNotFound(target.binaryURL.lastPathComponent)
            }
            let currentSHA = try computeStreamingSHA256(of: target.binaryURL)
            let backupSHA = try computeStreamingSHA256(of: backupURL)

            if !dryRun {
                let restoredUUID = (try? LCMachOBinaryEngine.parseMachO(at: backupURL))?.uuid
                let fm = FileManager.default
                let tempURL = target.binaryURL.deletingLastPathComponent()
                    .appendingPathComponent(".\(target.binaryURL.lastPathComponent).lc_restore_tmp_\(UUID().uuidString)")
                try? fm.removeItem(at: tempURL)
                do {
                    try fm.copyItem(at: backupURL, to: tempURL)
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempURL.path)
                    guard Darwin.rename(tempURL.path, target.binaryURL.path) == 0 else {
                        let err = errno
                        throw LCBinaryPatchError.ioFailed("Atomic restore rename failed: \(String(cString: strerror(err))).")
                    }
                    let restoredSHA = try computeStreamingSHA256(of: target.binaryURL)
                    guard restoredSHA == backupSHA else {
                        throw LCBinaryPatchError.verificationFailed("Post-restore SHA-256 mismatch (\(restoredSHA) != \(backupSHA)).")
                    }
                    try? fm.removeItem(at: backupURL)
                    LCMachOPatchHistoryStore.markAllActiveRevisionsReverted(
                        for: target.binaryURL,
                        uuid: restoredUUID,
                        afterRestoreSHA256: backupSHA
                    )
                } catch {
                    try? fm.removeItem(at: tempURL)
                    throw error
                }
            }
            return (backupURL, currentSHA, backupSHA)
        }

        var resignSummary = "Skipped (dry_run: true)"
        if !dryRun {
            if resign {
                await emitProgress(progressHandler, stage: "Signing", detail: "Re-signing restored binary for \(target.displayLabel)…")
                resignSummary = try await fixupAndResignPatchedTarget(target)
            } else {
                await lcRunOffMainNoThrow {
                    target.binaryURL.path.withCString { LCFixMachOCodeSignatureForSigning($0) }
                }
                resignSummary = "Skipped (resign: false)"
            }
        }

        let summary = """
        \(dryRun ? "DRY RUN — Backup Verified (not yet restored)." : "Restored Original Binary from Stock Backup.")
        - Target: \(target.displayLabel)
        - Binary: \(target.binaryURL.path)
        - Backup File: \(backupInfo.backupURL.path)\(dryRun ? " (present)" : " (restored & cleaned up)")
        - SHA-256 Before Restore: \(backupInfo.currentSHA)
        - SHA-256 Stock Backup:   \(backupInfo.backupSHA)
        - Re-sign Status: \(resignSummary)
        """
        return LCAgentToolExecutionOutcome(content: summary)
    }
}
