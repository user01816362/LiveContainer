//
//  LCAgentBinaryPatchTools.swift
//  LiveContainerSwiftUI
//
//  Native Mach-O 64-bit / FAT inspection, ARM64 instruction summary, atomic
//  hex/preset binary patching with backup & re-signing, composable on-device
//  IPA repacking/module-injection/signing, and PatchedIPAs management tools.
//

import CryptoKit
import Darwin
import Foundation
import ObjectiveC

// MARK: - Binary Patching & IPA Repacking Agent Tools

enum LCAgentBinaryPatchTools {
    private static let maxOutputChars = 28_000
    private static let maxInspectBytes = 4096
    private static let defaultInspectBytes = 64
    private static let maxPatternMatches = 25
    private static let searchChunkSize = 4 * 1024 * 1024
    private static let sha256ChunkSize = 1024 * 1024
    private static let patchedIPAsFolderName = "PatchedIPAs"
    private static let backupSuffix = ".lc_patch_backup"

    // MARK: - Tool Definitions

    static var toolDefinitions: [LCAgentToolDefinition] {
        [
            LCAgentToolDefinition(
                name: "binary_inspect_macho",
                description: "Inspect a 64-bit or FAT Mach-O binary from an installed LiveContainer app or an allowed local path (.app, .ipa, .dylib, or Mach-O). Parses ARM64 slice offset/size, LC_UUID, LC_ENCRYPTION_INFO_64 (cryptid), LC_SEGMENT_64/sections, dylibs, rpaths, LC_CODE_SIGNATURE, SHA-256; translates vmaddr <-> file_offset; dumps bytes with lightweight ARM64 disassembly; and searches hex byte patterns inside __TEXT.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or folder name of an installed LiveContainer app."),
                        "name": prop("string", "Display name of an installed LiveContainer app (used if bundle_id is omitted)."),
                        "source_path": prop("string", "Allowed local path to an .app, .ipa, .tipa, .dylib, or Mach-O inside Documents/, Modules/, StudioProjects/, AppGroup/, or tmp/."),
                        "binary_relative_path": prop("string", "Optional relative path inside an .app bundle (e.g. 'Frameworks/Foo.framework/Foo'); defaults to the main executable."),
                        "vmaddr": prop("string", "Optional virtual address in hex (prefer '0x' prefix, e.g. '0x1008157d4'; unprefixed strings default to hex, JSON integers are decimal) to translate to file_offset and inspect bytes. Mutually exclusive with file_offset."),
                        "file_offset": prop("string", "Optional offset inside the ARM64 slice (or file). Prefix '0x' for hex (e.g. '0x8157d4'); digit-only strings without '0x' (e.g. '8476628') are parsed as decimal. Mutually exclusive with vmaddr."),
                        "length": prop("integer", "Number of bytes to dump in hex + ARM64 summary (default 64, max 4096)."),
                        "find_hex": prop("string", "Optional hex byte pattern with optional '??' wildcards (e.g. 'ff c3 00 d1', 'fd 7b ?? a9', or 'c0035fd6') to search inside __TEXT (returns up to 25 matches).")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "binary_patch_macho",
                description: "Atomically validate and apply byte/ARM64-preset/ARM64-asm patches to an unencrypted 64-bit Mach-O binary, inspect versioned patch history ('list_revisions'), revert an individual revision ('revert_revision'), or restore the stock .lc_patch_backup ('revert_to_stock' / revert_backup: true). Validates LC_UUID, cryptid == 0, bounds, and every expected_hex byte before writing. Creates a stock .lc_patch_backup once, records versioned JSON history in .lc_patch_history/, writes atomically via temp copy + rename, re-verifies all patched bytes, computes before/after SHA-256, and optionally re-signs. Mutating an installed app in-place requires confirm: true unless dry_run: true.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or folder name of an installed LiveContainer app."),
                        "name": prop("string", "Display name of an installed LiveContainer app (used if bundle_id is omitted)."),
                        "source_path": prop("string", "Allowed local path to a Mach-O binary or .app bundle inside Documents/, Modules/, StudioProjects/, AppGroup/, or tmp/."),
                        "binary_relative_path": prop("string", "Optional relative path inside an .app bundle (defaults to main executable)."),
                        "action": .object([
                            "type": .string("string"),
                            "enum": .array([
                                .string("patch"),
                                .string("revert_to_stock"),
                                .string("list_revisions"),
                                .string("revert_revision")
                            ]),
                            "description": .string("Operation to perform: 'patch' (default), 'list_revisions' (read-only patch history), 'revert_revision' (revert a single revision_id cleanly), or 'revert_to_stock' (restore original .lc_patch_backup).")
                        ]),
                        "revision_id": prop("string", "Revision ID (or unique prefix) from list_revisions to undo when action is 'revert_revision'."),
                        "label": prop("string", "Optional human label for this patch transaction recorded in patch history."),
                        "expected_uuid": prop("string", "Optional LC_UUID guard; aborts with zero writes if the Mach-O UUID does not match."),
                        "patches": .object([
                            "type": .string("array"),
                            "description": .string("Ordered patch entries to apply atomically (required for action 'patch')."),
                            "items": .object([
                                "type": .string("object"),
                                "properties": .object([
                                    "label": prop("string", "Optional human label (e.g. '+[FIRInstallations load]')."),
                                    "vmaddr": prop("string", "Virtual address in hex (prefer '0x' prefix, e.g. '0x1008157d4'; unprefixed strings are hex, JSON integers are decimal); mutually exclusive with file_offset."),
                                    "file_offset": prop("string", "Offset inside the ARM64 slice: prefix '0x' for hex (e.g. '0x8157d4'); digit-only strings without '0x' are parsed as decimal; mutually exclusive with vmaddr."),
                                    "expected_hex": prop("string", "Optional original bytes in hex verified byte-for-byte before patching."),
                                    "patch_hex": prop("string", "Replacement bytes in hex (e.g. 'c0 03 5f d6'); mutually exclusive with preset and asm."),
                                    "asm": prop("string", "ARM64 assembly instructions assembled at this patch's vmaddr and round-trip verified (e.g. 'mov x0, #1; ret'); mutually exclusive with patch_hex and preset."),
                                    "preset": .object([
                                        "type": .string("string"),
                                        "enum": .array([
                                            .string("ret"),
                                            .string("nop"),
                                            .string("return_0"),
                                            .string("return_false"),
                                            .string("return_nil"),
                                            .string("return_1"),
                                            .string("return_true"),
                                            .string("b_plus_4")
                                        ]),
                                        "description": .string("ARM64 patch preset: 'ret' (c0035fd6), 'nop'/'b_plus_4' (1f2003d5), 'return_0'/'return_false'/'return_nil' (000080d2c0035fd6), 'return_1'/'return_true' (200080d2c0035fd6); mutually exclusive with patch_hex and asm.")
                                    ])
                                ])
                            ])
                        ]),
                        "dry_run": prop("boolean", "Validate UUID, cryptid == 0, bounds, addresses, and expected_hex without modifying disk (default false)."),
                        "resign": prop("boolean", "Run LCFixMachOCodeSignatureForSigning and re-sign after patching/reverting (default true)."),
                        "revert_backup": prop("boolean", "Legacy alias for action: 'revert_to_stock' — restore the original binary from its .lc_patch_backup file (default false)."),
                        "confirm": prop("boolean", "Required true when mutating an installed app in-place (when dry_run is false).")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "ipa_repack_and_sign",
                description: "Stage an installed LiveContainer app or local .ipa/.tipa/.app into an isolated copy (never mutating the original), compose binary patches, module injection (.dylib/.framework/.deb/.zip with automatic ElleKit/Substrate remapping), component removal, Mach-O load-command edits, Info.plist metadata edits, and signing ('unsigned', 'livecontainer_cert', or 'adhoc'), then save the final .ipa to Documents/PatchedIPAs/ and optionally install it into LiveContainer.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or folder name of an installed LiveContainer app to stage."),
                        "name": prop("string", "Display name of an installed LiveContainer app (used if bundle_id is omitted)."),
                        "source_path": prop("string", "Allowed local path to an .ipa, .tipa, or .app inside Documents/, Modules/, StudioProjects/, AppGroup/, or tmp/."),
                        "binary_patches": .object([
                            "type": .string("array"),
                            "description": .string("Optional byte/preset Mach-O patches applied to staged binaries."),
                            "items": .object([
                                "type": .string("object"),
                                "properties": .object([
                                    "binary_relative_path": prop("string", "Optional relative path inside the .app bundle (defaults to main executable)."),
                                    "expected_uuid": prop("string", "Optional LC_UUID guard for this binary."),
                                    "label": prop("string", "Optional human description of this patch."),
                                    "vmaddr": prop("string", "Virtual address in hex (prefer '0x' prefix, e.g. '0x1008157d4'; unprefixed strings are hex, JSON integers are decimal); mutually exclusive with file_offset."),
                                    "file_offset": prop("string", "Offset inside the ARM64 slice: prefix '0x' for hex (e.g. '0x8157d4'); digit-only strings without '0x' are parsed as decimal; mutually exclusive with vmaddr."),
                                    "expected_hex": prop("string", "Optional original hex bytes to verify before patching."),
                                    "patch_hex": prop("string", "Replacement hex bytes."),
                                    "asm": prop("string", "ARM64 assembly instructions assembled at vmaddr (e.g. 'mov x0, #1; ret')."),
                                    "preset": prop("string", "ARM64 preset ('ret', 'nop', 'return_0', 'return_false', 'return_nil', 'return_1', 'return_true', 'b_plus_4').")
                                ])
                            ])
                        ]),
                        "inject_modules": .object([
                            "type": .string("array"),
                            "description": .string("Optional list of modules (.dylib, .framework, .deb, or .zip in allowed directories) to inject."),
                            "items": .object([
                                "type": .string("object"),
                                "properties": .object([
                                    "path": prop("string", "Path to .dylib, .framework, .deb, or .zip in an allowed directory."),
                                    "weak_link": prop("boolean", "Use LC_LOAD_WEAK_DYLIB (default false)."),
                                    "inject_into_extensions": prop("boolean", "Also inject into app extensions (default false).")
                                ]),
                                "required": .array([.string("path")])
                            ])
                        ]),
                        "remove_components": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("Optional list of embedded Frameworks, Dylibs, PlugIns, or Watch apps (by name, relative path, or load-command path) to remove cleanly.")
                        ]),
                        "macho_edits": .object([
                            "type": .string("array"),
                            "description": .string("Optional direct Mach-O load-command edits."),
                            "items": .object([
                                "type": .string("object"),
                                "properties": .object([
                                    "binary_relative_path": prop("string", "Optional relative path inside .app (defaults to main executable)."),
                                    "action": .object([
                                        "type": .string("string"),
                                        "enum": .array([
                                            .string("remove_dylib"),
                                            .string("change_dylib"),
                                            .string("ensure_rpath"),
                                            .string("remove_rpath"),
                                            .string("strip_signature"),
                                            .string("inject_dylib"),
                                            .string("set_dylib_id")
                                        ]),
                                        "description": .string("Load-command edit operation.")
                                    ]),
                                    "path": prop("string", "Dylib path, rpath, or install name for remove_dylib/ensure_rpath/remove_rpath/inject_dylib/set_dylib_id."),
                                    "old_path": prop("string", "Existing dylib path for change_dylib."),
                                    "new_path": prop("string", "Replacement dylib path for change_dylib."),
                                    "weak_link": prop("boolean", "Use LC_LOAD_WEAK_DYLIB when action is inject_dylib (default false).")
                                ]),
                                "required": .array([.string("action")])
                            ])
                        ]),
                        "metadata": .object([
                            "type": .string("object"),
                            "description": .string("Optional Info.plist metadata overrides."),
                            "properties": .object([
                                "display_name": prop("string", "CFBundleDisplayName override."),
                                "bundle_name": prop("string", "CFBundleName override."),
                                "bundle_id": prop("string", "CFBundleIdentifier override."),
                                "short_version": prop("string", "CFBundleShortVersionString override."),
                                "build_version": prop("string", "CFBundleVersion override."),
                                "min_ios_version": prop("string", "MinimumOSVersion override."),
                                "update_extension_bundle_ids": prop("boolean", "Propagate bundle ID change to PlugIns/Watch (default true)."),
                                "update_localized_names": prop("boolean", "Also update InfoPlist.strings display/bundle names across .lproj localizations when renaming (default true)."),
                                "remove_supported_devices": prop("boolean", "Strip UISupportedDevices (default true for standalone export)."),
                                "enable_file_sharing": prop("boolean", "Set UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace."),
                                "remove_url_schemes": prop("boolean", "Strip CFBundleURLTypes.")
                            ])
                        ]),
                        "signing_mode": .object([
                            "type": .string("string"),
                            "enum": .array([.string("unsigned"), .string("livecontainer_cert"), .string("adhoc")]),
                            "description": .string("Output signing mode: 'unsigned' (default, stripped + ARM64e fixup for sideloaders), 'livecontainer_cert' (sign with imported LiveContainer certificate), or 'adhoc' (ad-hoc sign main executable).")
                        ]),
                        "output_name": prop("string", "Optional output IPA filename stem (defaults to '<AppName>_Patched')."),
                        "install_to_livecontainer": prop("boolean", "Immediately install the generated IPA into LiveContainer (default false)."),
                        "replace_existing": prop("boolean", "When install_to_livecontainer=true, replace an existing app with the same bundle ID (default true). Set false to install alongside.")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "patched_ipas_list",
                description: "List generated patched IPAs stored in Documents/PatchedIPAs/ (filename, size, modified date, path), or delete a specific file when delete_filename and confirm: true are provided.",
                inputSchema: schema(
                    properties: [
                        "delete_filename": prop("string", "Optional filename inside Documents/PatchedIPAs/ to delete."),
                        "confirm": prop("boolean", "Required true when deleting a file with delete_filename.")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "package_inspect",
                description: "Read-only pre-flight inspection of an .ipa, .tipa, .app bundle, or installed LiveContainer app before ipa_repack_and_sign: bundle metadata, Info.plist highlights, architectures, encryption (cryptid), PlugIns/extensions, Watch apps, frameworks, linked dylibs, exportable Mach-O binaries, entitlements summary, and provisioning profile summary.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or folder name of an installed LiveContainer app."),
                        "name": prop("string", "Display name of an installed LiveContainer app (used if bundle_id is omitted)."),
                        "source_path": prop("string", "Allowed local path to an .ipa, .tipa, or .app inside Documents/, Modules/, StudioProjects/, AppGroup/, or tmp/.")
                    ],
                    required: []
                )
            )
        ]
    }

    // MARK: - Execution Entry Point

    static func execute(
        toolCall: LCAgentToolCall,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome? {
        let args = toolCall.decodedArguments() ?? [:]
        switch toolCall.name {
        case "binary_inspect_macho":
            return await executeBinaryInspectMachO(args: args, progressHandler: progressHandler)
        case "binary_patch_macho":
            return await executeBinaryPatchMachO(args: args, progressHandler: progressHandler)
        case "ipa_repack_and_sign":
            return await executeIPARepackAndSign(args: args, progressHandler: progressHandler)
        case "patched_ipas_list":
            return await executePatchedIPAsList(args: args)
        case "package_inspect":
            return await executePackageInspect(args: args, progressHandler: progressHandler)
        default:
            return nil
        }
    }

    // MARK: - Tool 1: binary_inspect_macho

    private static func executeBinaryInspectMachO(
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

    private static func executeBinaryPatchMachO(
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

    // MARK: - Tool 3: ipa_repack_and_sign

    private struct ModuleInjectionRequest: Sendable {
        let url: URL
        let sourceLabel: String
        let weakLink: Bool
        let injectIntoExtensions: Bool
    }

    private struct MachOEditRequest: Sendable {
        let binaryRelativePath: String?
        let action: String
        let path: String?
        let oldPath: String?
        let newPath: String?
        let weakLink: Bool
    }

    private struct ScopedBinaryPatchRequest: Sendable {
        let binaryRelativePath: String?
        let expectedUUID: String?
        let spec: LCMachOBinaryEngine.PatchSpec
    }

    private static func executeIPARepackAndSign(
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

    private static func executePatchedIPAsList(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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

    // MARK: - Tool 5: package_inspect

    private struct ResolvedPackageTarget: Sendable {
        let displayLabel: String
        let sourceKind: String
        let appBundleURL: URL
        let archiveSize: Int64?
        let tempCleanupURL: URL?

        func cleanup() {
            if let tempCleanupURL {
                LCPackageStagingManager.unregisterActiveSession(tempCleanupURL.lastPathComponent)
                try? FileManager.default.removeItem(at: tempCleanupURL)
            }
        }
    }

    private static func resolvePackageInspectTarget(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> ResolvedPackageTarget {
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !sourcePath.isEmpty {
            let resolvedURL = try resolveAllowedLocalPath(sourcePath, preferModules: false)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                throw LCBinaryPatchError.fileNotFound("Source path not found: '\(sourcePath)'.")
            }
            try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)

            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                await emitProgress(progressHandler, stage: "Extracting", detail: "Extracting \(resolvedURL.lastPathComponent) for inspection…")
                return try await lcRunOffMain { () throws -> ResolvedPackageTarget in
                    let fm = FileManager.default
                    let archiveSize = (try? fm.attributesOfItem(atPath: resolvedURL.path)[.size] as? NSNumber)?.int64Value
                    let tempDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)
                    do {
                        if let extractError = LCExtractArchiveAtPath(resolvedURL.path, tempDir.path, .normalizePermissions, nil) {
                            throw LCBinaryPatchError.ioFailed("Failed to extract archive '\(resolvedURL.lastPathComponent)': \(extractError)")
                        }
                        let appURL = try locateAppBundleInExtractedIPA(rootDir: tempDir, fileManager: fm)
                        return ResolvedPackageTarget(
                            displayLabel: "\(resolvedURL.lastPathComponent)/\(appURL.lastPathComponent)",
                            sourceKind: ext.uppercased(),
                            appBundleURL: appURL,
                            archiveSize: archiveSize,
                            tempCleanupURL: tempDir
                        )
                    } catch {
                        LCPackageStagingManager.unregisterActiveSession(tempDir.lastPathComponent)
                        try? fm.removeItem(at: tempDir)
                        throw error
                    }
                }
            }

            if isDir.boolValue && ext == "app" {
                return ResolvedPackageTarget(
                    displayLabel: resolvedURL.lastPathComponent,
                    sourceKind: ".app bundle",
                    appBundleURL: resolvedURL,
                    archiveSize: nil,
                    tempCleanupURL: nil
                )
            }

            throw LCBinaryPatchError.invalidArgument(
                "package_inspect requires an .ipa, .tipa, or .app bundle (got '\(resolvedURL.lastPathComponent)'). For a standalone Mach-O file, use binary_inspect_macho."
            )
        }

        let app = try await lookupInstalledApp(bundleId: bundleId, name: name)
        let bundleURL = URL(fileURLWithPath: app.bundlePath, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundleURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCBinaryPatchError.fileNotFound("App bundle directory does not exist on disk for '\(app.displayName)'.")
        }
        return ResolvedPackageTarget(
            displayLabel: "\(app.displayName) (\(app.bundleId))",
            sourceKind: "Installed App",
            appBundleURL: bundleURL,
            archiveSize: nil,
            tempCleanupURL: nil
        )
    }

    private static func executePackageInspect(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let target = try await resolvePackageInspectTarget(args: args, progressHandler: progressHandler)
            defer { target.cleanup() }

            await emitProgress(progressHandler, stage: "Inspecting", detail: "Inspecting \(target.displayLabel)…")
            let snapshot = try await LCPackageStagingManager.inspectStagedBundle(
                at: target.appBundleURL,
                mode: .standaloneExport
            )

            let report = try await lcRunOffMain { () throws -> String in
                let fm = FileManager.default
                let bundleURL = target.appBundleURL
                let meta = snapshot.metadata
                let iso = ISO8601DateFormatter()

                var lines: [String] = []
                lines.append("Package Inspection: \(target.displayLabel) [\(target.sourceKind)]")
                lines.append("- Display Name: \(meta.displayName) | Bundle Name: \(meta.bundleName)")
                lines.append("- Bundle ID: \(meta.bundleIdentifier)")
                lines.append("- Version: \(meta.shortVersion) (build \(meta.buildVersion)) | Min iOS: \(meta.minimumOSVersion.isEmpty ? "unspecified" : meta.minimumOSVersion)")
                lines.append("- Main Executable: \(snapshot.executableName) | Architectures: \(snapshot.architectures.isEmpty ? "unknown" : snapshot.architectures.joined(separator: ", "))")
                var sizeLine = "- Bundle Size: \(snapshot.formattedBundleSize) (\(snapshot.bundleSize) bytes)"
                if let archiveSize = target.archiveSize {
                    sizeLine += " | Archive Size: \(ByteCountFormatter.string(fromByteCount: archiveSize, countStyle: .file)) (\(archiveSize) bytes)"
                }
                lines.append(sizeLine)
                lines.append("- Substrate/ElleKit Embedded: \(snapshot.alreadyHasSubstrate)")

                // Info.plist highlights
                let infoURL = bundleURL.appendingPathComponent("Info.plist")
                if let infoData = try? Data(contentsOf: infoURL),
                   let infoDict = try? PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any] {
                    var highlights: [String] = []
                    if let sdk = infoDict["DTSDKName"] as? String, !sdk.isEmpty {
                        highlights.append("sdk=\(sdk)")
                    }
                    if let families = infoDict["UIDeviceFamily"] as? [Int], !families.isEmpty {
                        let names = families.map { $0 == 1 ? "iPhone" : ($0 == 2 ? "iPad" : "\($0)") }
                        highlights.append("deviceFamily=\(names.joined(separator: "/"))")
                    }
                    if let supported = infoDict["UISupportedDevices"] as? [String], !supported.isEmpty {
                        highlights.append("UISupportedDevices=\(supported.count)")
                    }
                    highlights.append("fileSharing=\(meta.hasFileSharingEnabled)")
                    if let urlTypes = infoDict["CFBundleURLTypes"] as? [[String: Any]] {
                        let schemes = Array(Set(urlTypes.flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }.filter { !$0.isEmpty })).sorted()
                        if !schemes.isEmpty {
                            let preview = schemes.prefix(10).joined(separator: ", ")
                            let more = schemes.count > 10 ? " (+\(schemes.count - 10) more)" : ""
                            highlights.append("urlSchemes=[\(preview)\(more)]")
                        }
                    }
                    if let bgModes = infoDict["UIBackgroundModes"] as? [String], !bgModes.isEmpty {
                        highlights.append("backgroundModes=[\(bgModes.joined(separator: ", "))]")
                    }
                    if let ats = infoDict["NSAppTransportSecurity"] as? [String: Any],
                       (ats["NSAllowsArbitraryLoads"] as? NSNumber)?.boolValue == true {
                        highlights.append("ATS.allowsArbitraryLoads=true")
                    }
                    if let queries = infoDict["LSApplicationQueriesSchemes"] as? [String], !queries.isEmpty {
                        highlights.append("querySchemes=\(queries.count)")
                    }
                    let lprojCount = ((try? fm.contentsOfDirectory(at: bundleURL, includingPropertiesForKeys: nil, options: [])) ?? [])
                        .filter { $0.pathExtension.lowercased() == "lproj" }
                        .count
                    if lprojCount > 0 {
                        highlights.append("localizations=\(lprojCount)")
                    }
                    if !highlights.isEmpty {
                        lines.append("- Info.plist: \(highlights.joined(separator: " | "))")
                    }
                }

                // Main executable Mach-O status (encryption, UUID, signature, rpaths)
                let mainExecURL = snapshot.executableURL ?? LCBoundedFileReader.resolveMachOExecutableURL(for: bundleURL)
                if let execURL = mainExecURL, let parsed = try? LCMachOBinaryEngine.parseMachO(at: execURL) {
                    let encText: String
                    if let enc = parsed.encryptionInfo {
                        encText = enc.cryptid != 0 ? "ENCRYPTED (cryptid=\(enc.cryptid))" : "decrypted (cryptid=0)"
                    } else {
                        encText = "none (unencrypted)"
                    }
                    let sigValid = execURL.path.withCString { checkCodeSignature($0) }
                    let sigText = parsed.codeSignature != nil
                        ? "present (checkCodeSignature=\(sigValid ? "valid" : "invalid/unsigned"))"
                        : "unsigned"
                    let hasModuleLoader = parsed.dylibs.contains { $0.path.contains("ModuleLoader.dylib") || $0.path.contains("TweakLoader.dylib") }
                    let lcPatchedNote = (parsed.fileTypeName == "MH_DYLIB" || hasModuleLoader) ? " | lcPatched=true" : ""
                    lines.append("- Main Mach-O: type=\(parsed.fileTypeName) | uuid=\(parsed.uuid ?? "None") | encryption=\(encText) | signature=\(sigText)\(lcPatchedNote)")
                    if !parsed.rpaths.isEmpty {
                        lines.append("- LC_RPATH: \(parsed.rpaths.joined(separator: ", "))")
                    }
                } else {
                    lines.append("- Main Mach-O: 64-bit header details unavailable (e.g., 32-bit or non-standard Mach-O)")
                }

                // Provisioning profile summary (embedded.mobileprovision)
                var provisionEntitlements: [String: Any]? = nil
                let provURL = bundleURL.appendingPathComponent("embedded.mobileprovision")
                if let provData = try? Data(contentsOf: provURL),
                   let startRange = provData.range(of: Data("<?xml".utf8)) ?? provData.range(of: Data("<plist".utf8)),
                   let endRange = provData.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<provData.endIndex),
                   let provObj = try? PropertyListSerialization.propertyList(
                       from: Data(provData[startRange.lowerBound..<endRange.upperBound]),
                       options: [],
                       format: nil
                   ) as? [String: Any] {
                    var provParts: [String] = []
                    if let pName = provObj["Name"] as? String { provParts.append("name=\(pName)") }
                    if let team = provObj["TeamName"] as? String { provParts.append("team=\(team)") }
                    if let teamIds = provObj["TeamIdentifier"] as? [String], !teamIds.isEmpty {
                        provParts.append("teamId=\(teamIds.joined(separator: ","))")
                    }
                    if let uuid = provObj["UUID"] as? String { provParts.append("uuid=\(uuid)") }
                    if let exp = provObj["ExpirationDate"] as? Date { provParts.append("expires=\(iso.string(from: exp))") }
                    if (provObj["ProvisionsAllDevices"] as? NSNumber)?.boolValue == true {
                        provParts.append("provisionsAllDevices=true")
                    } else if let devices = provObj["ProvisionedDevices"] as? [String] {
                        provParts.append("devices=\(devices.count)")
                    }
                    if let ents = provObj["Entitlements"] as? [String: Any] {
                        provisionEntitlements = ents
                        if let appId = ents["application-identifier"] as? String {
                            provParts.append("appId=\(appId)")
                        }
                        if let taskAllow = ents["get-task-allow"] as? NSNumber {
                            provParts.append("get-task-allow=\(taskAllow.boolValue)")
                        }
                    }
                    lines.append("- Provisioning Profile: \(provParts.isEmpty ? "present" : provParts.joined(separator: " | "))")
                } else {
                    lines.append("- Provisioning Profile: none (no embedded.mobileprovision)")
                }

                // Entitlements summary (embedded Mach-O code signature, fallback note to provisioning profile)
                let execEntXML: String? = mainExecURL.flatMap { url in
                    let xml: String? = getExecutableEntitlementXML(url.path)
                    return (xml?.isEmpty == false) ? xml : nil
                }
                if let execEntXML,
                   let xmlData = execEntXML.data(using: .utf8),
                   let entDict = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any],
                   !entDict.isEmpty {
                    let keys = entDict.keys.sorted()
                    lines.append("")
                    lines.append("Entitlements (\(keys.count) key(s) in main executable):")
                    for key in keys.prefix(25) {
                        lines.append("  - \(key): \(formatPlistSummaryValue(entDict[key]))")
                    }
                    if keys.count > 25 {
                        lines.append("  … (\(keys.count - 25) more entitlement key(s))")
                    }
                } else if let provisionEntitlements, !provisionEntitlements.isEmpty {
                    let keys = provisionEntitlements.keys.sorted()
                    lines.append("")
                    lines.append("Entitlements: none embedded in main executable; provisioning profile template has \(keys.count) key(s):")
                    for key in keys.prefix(20) {
                        lines.append("  - \(key): \(formatPlistSummaryValue(provisionEntitlements[key]))")
                    }
                    if keys.count > 20 {
                        lines.append("  … (\(keys.count - 20) more key(s))")
                    }
                } else {
                    lines.append("- Entitlements: none (unsigned/empty)")
                }

                // Components: PlugIns, Watch, Frameworks, Linked Dylibs
                let plugins = snapshot.components.filter { $0.kind == .appExtension }
                let watchApps = snapshot.components.filter { $0.kind == .watchApp }
                let frameworks = snapshot.components.filter { $0.kind == .framework }
                let linkedDylibs = snapshot.components.filter { $0.kind == .linkedDylib }

                lines.append("")
                lines.append("Components: \(plugins.count) extension(s), \(watchApps.count) Watch app(s), \(frameworks.count) framework/embedded dylib(s), \(linkedDylibs.count) extra non-system dylib(s), \(snapshot.hiddenSystemDylibCount) system dylib(s)")

                if !plugins.isEmpty {
                    lines.append("App Extensions / PlugIns (\(plugins.count)):")
                    for item in plugins.prefix(30) {
                        var extMeta = ""
                        if let rel = item.bundleRelativePath,
                           let extData = try? Data(contentsOf: bundleURL.appendingPathComponent(rel).appendingPathComponent("Info.plist")),
                           let extPlist = try? PropertyListSerialization.propertyList(from: extData, format: nil) as? [String: Any] {
                            let extId = extPlist["CFBundleIdentifier"] as? String
                            let extPt = (extPlist["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String
                            let parts = [extId, extPt].compactMap { $0 }.filter { !$0.isEmpty }
                            if !parts.isEmpty { extMeta = " | \(parts.joined(separator: ", "))" }
                        }
                        let sizeStr = item.formattedSize.isEmpty ? "" : " (\(item.formattedSize))"
                        lines.append("  - \(item.name)\(sizeStr) [\(item.bundleRelativePath ?? item.subtitle)]\(extMeta)")
                    }
                    if plugins.count > 30 {
                        lines.append("  … (\(plugins.count - 30) more extension(s))")
                    }
                }

                if !watchApps.isEmpty {
                    lines.append("Watch Apps (\(watchApps.count)):")
                    for item in watchApps.prefix(15) {
                        let sizeStr = item.formattedSize.isEmpty ? "" : " (\(item.formattedSize))"
                        lines.append("  - \(item.name)\(sizeStr) [\(item.bundleRelativePath ?? item.subtitle)]")
                    }
                }

                if !frameworks.isEmpty {
                    lines.append("Frameworks & Embedded Dylibs (\(frameworks.count)):")
                    for item in frameworks.prefix(40) {
                        let sizeStr = item.formattedSize.isEmpty ? "" : " (\(item.formattedSize))"
                        let weakTag = item.isWeakLinked ? " [weak]" : ""
                        let depTag = item.dependentNames.isEmpty ? "" : " (usedBy: \(item.dependentNames.prefix(3).joined(separator: ", "))\(item.dependentNames.count > 3 ? "…" : ""))"
                        lines.append("  - \(item.name)\(sizeStr)\(weakTag) [\(item.bundleRelativePath ?? item.subtitle)]\(depTag)")
                    }
                    if frameworks.count > 40 {
                        lines.append("  … (\(frameworks.count - 40) more omitted)")
                    }
                }

                if !linkedDylibs.isEmpty {
                    lines.append("Additional Non-System Linked Dylibs (\(linkedDylibs.count)):")
                    for item in linkedDylibs.prefix(30) {
                        let weakTag = item.isWeakLinked ? " [weak]" : ""
                        let sizeStr = item.formattedSize.isEmpty ? "" : " (\(item.formattedSize))"
                        lines.append("  - \(item.name)\(sizeStr)\(weakTag) [\(item.loadCommandPath ?? item.subtitle)]")
                    }
                    if linkedDylibs.count > 30 {
                        lines.append("  … (\(linkedDylibs.count - 30) more omitted)")
                    }
                }

                // Exportable Mach-O binaries summary
                let exportable = (try? lcListExportableBinaries(bundlePath: bundleURL.path)) ?? []
                let allTargets = LCMachOParser.listBundleTargets(bundleURL: bundleURL)
                lines.append("")
                lines.append("Exportable Binaries: \(exportable.count) (total inspectable Mach-O targets: \(allTargets.count))")
                for item in exportable.prefix(40) {
                    lines.append("  - [\(item.kind.rawValue)] \(item.relativePath)")
                }
                if exportable.count > 40 {
                    lines.append("  … (\(exportable.count - 40) more exportable item(s) omitted)")
                }

                return LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n"))
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(report))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private static func formatPlistSummaryValue(_ value: Any?) -> String {
        guard let value else { return "null" }
        if let str = value as? String {
            return str.count > 120 ? String(str.prefix(120)) + "…" : str
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        if let arr = value as? [Any] {
            let preview = arr.prefix(5).map { formatPlistSummaryValue($0) }.joined(separator: ", ")
            let suffix = arr.count > 5 ? ", … (\(arr.count) total)" : ""
            return "[\(preview)\(suffix)]"
        }
        if let dict = value as? [String: Any] {
            return "{\(dict.count) key(s)}"
        }
        if let data = value as? Data {
            return "<\(data.count) bytes>"
        }
        if let date = value as? Date {
            return ISO8601DateFormatter().string(from: date)
        }
        return String(describing: value)
    }

    // MARK: - Signing & Installation Helpers

    private static func fixupAndResignPatchedTarget(_ target: ResolvedMutableTarget) async throws -> String {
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

    // MARK: - Target Resolution & Sandbox Containment

    private struct ResolvedInstalledAppInfo: Sendable {
        let displayName: String
        let bundleId: String
        let bundlePath: String
        let relativeBundlePath: String?
        let moduleFolder: String?
    }

    struct ResolvedInspectTarget: Sendable {
        let displayLabel: String
        let binaryURL: URL
        let binaryRelativePath: String?
        let tempCleanupURL: URL?

        func cleanup() {
            if let tempCleanupURL {
                LCPackageStagingManager.unregisterActiveSession(tempCleanupURL.lastPathComponent)
                try? FileManager.default.removeItem(at: tempCleanupURL)
            }
        }
    }

    private struct ResolvedMutableTarget: Sendable {
        let displayLabel: String
        let binaryURL: URL
        let appBundleURL: URL?
        let installedApp: ResolvedInstalledAppInfo?
    }

    private struct StagedRepackSource: Sendable {
        let session: LCPackageStagingSession
        let sourceLabel: String
    }

    static func resolveInspectableBinaryTarget(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> ResolvedInspectTarget {
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let relPath = args["binary_relative_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRelPath = (relPath?.isEmpty == false) ? relPath : nil

        if !sourcePath.isEmpty {
            let resolvedURL = try resolveAllowedLocalPath(sourcePath, preferModules: false)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                throw LCBinaryPatchError.fileNotFound("Path not found: '\(sourcePath)'.")
            }
            try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)

            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                await emitProgress(progressHandler, stage: "Extracting", detail: "Extracting \(resolvedURL.lastPathComponent) for inspection…")
                return try await lcRunOffMain { () throws -> ResolvedInspectTarget in
                    let fm = FileManager.default
                    let tempDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)
                    do {
                        if let extractError = LCExtractArchiveAtPath(resolvedURL.path, tempDir.path, .normalizePermissions, nil) {
                            throw LCBinaryPatchError.ioFailed("Failed to extract IPA '\(resolvedURL.lastPathComponent)': \(extractError)")
                        }
                        let appURL = try locateAppBundleInExtractedIPA(rootDir: tempDir, fileManager: fm)
                        let binURL = try resolveBinaryInsideBundle(bundleURL: appURL, relativePath: normalizedRelPath)
                        return ResolvedInspectTarget(
                            displayLabel: "\(resolvedURL.lastPathComponent)/\(appURL.lastPathComponent)",
                            binaryURL: binURL,
                            binaryRelativePath: normalizedRelPath ?? binURL.lastPathComponent,
                            tempCleanupURL: tempDir
                        )
                    } catch {
                        LCPackageStagingManager.unregisterActiveSession(tempDir.lastPathComponent)
                        try? fm.removeItem(at: tempDir)
                        throw error
                    }
                }
            }

            if isDir.boolValue {
                let binURL = try resolveBinaryInsideBundle(bundleURL: resolvedURL, relativePath: normalizedRelPath)
                return ResolvedInspectTarget(
                    displayLabel: resolvedURL.lastPathComponent,
                    binaryURL: binURL,
                    binaryRelativePath: normalizedRelPath ?? binURL.lastPathComponent,
                    tempCleanupURL: nil
                )
            }

            return ResolvedInspectTarget(
                displayLabel: resolvedURL.lastPathComponent,
                binaryURL: resolvedURL,
                binaryRelativePath: nil,
                tempCleanupURL: nil
            )
        }

        let app = try await lookupInstalledApp(bundleId: bundleId, name: name)
        let bundleURL = URL(fileURLWithPath: app.bundlePath, isDirectory: true)
        let binURL = try resolveBinaryInsideBundle(bundleURL: bundleURL, relativePath: normalizedRelPath)
        return ResolvedInspectTarget(
            displayLabel: "\(app.displayName) (\(app.bundleId))",
            binaryURL: binURL,
            binaryRelativePath: normalizedRelPath ?? binURL.lastPathComponent,
            tempCleanupURL: nil
        )
    }

    private static func resolvePatchableBinaryTarget(args: [String: LCJSONValue]) async throws -> ResolvedMutableTarget {
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let relPath = args["binary_relative_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRelPath = (relPath?.isEmpty == false) ? relPath : nil

        if !sourcePath.isEmpty {
            let resolvedURL = try resolveAllowedLocalPath(sourcePath, preferModules: false)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                throw LCBinaryPatchError.fileNotFound("Path not found: '\(sourcePath)'.")
            }
            try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)

            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                throw LCBinaryPatchError.invalidArgument(
                    "Cannot patch an .ipa archive directly with binary_patch_macho. Use ipa_repack_and_sign with source_path + binary_patches instead."
                )
            }

            if isDir.boolValue {
                let binURL = try resolveBinaryInsideBundle(bundleURL: resolvedURL, relativePath: normalizedRelPath)
                var matchingInstalledApp = await findInstalledAppContaining(url: binURL)
                if matchingInstalledApp == nil {
                    matchingInstalledApp = await findInstalledAppContaining(url: resolvedURL)
                }
                if matchingInstalledApp != nil {
                    try await requireUnlockedIfPathInsideInstalledApp(binURL)
                }
                return ResolvedMutableTarget(
                    displayLabel: matchingInstalledApp.map { "\($0.displayName) (\($0.bundleId))" } ?? resolvedURL.lastPathComponent,
                    binaryURL: binURL,
                    appBundleURL: matchingInstalledApp.map { URL(fileURLWithPath: $0.bundlePath, isDirectory: true) } ?? (ext == "app" ? resolvedURL : nil),
                    installedApp: matchingInstalledApp
                )
            }

            let matchingInstalledApp = await findInstalledAppContaining(url: resolvedURL)
            if matchingInstalledApp != nil {
                try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)
            }
            return ResolvedMutableTarget(
                displayLabel: matchingInstalledApp.map { "\($0.displayName) (\($0.bundleId))" } ?? resolvedURL.lastPathComponent,
                binaryURL: resolvedURL,
                appBundleURL: matchingInstalledApp.map { URL(fileURLWithPath: $0.bundlePath, isDirectory: true) },
                installedApp: matchingInstalledApp
            )
        }

        let app = try await lookupInstalledApp(bundleId: bundleId, name: name)
        let bundleURL = URL(fileURLWithPath: app.bundlePath, isDirectory: true)
        let binURL = try resolveBinaryInsideBundle(bundleURL: bundleURL, relativePath: normalizedRelPath)
        return ResolvedMutableTarget(
            displayLabel: "\(app.displayName) (\(app.bundleId))",
            binaryURL: binURL,
            appBundleURL: bundleURL,
            installedApp: app
        )
    }

    private static func stageSourceForRepack(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> StagedRepackSource {
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !sourcePath.isEmpty {
            let resolvedURL = try resolveAllowedLocalPath(sourcePath, preferModules: false)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                throw LCBinaryPatchError.fileNotFound("Source path not found: '\(sourcePath)'.")
            }
            try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)

            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                let session = try await stageIPAOnMainActor(at: resolvedURL, progressHandler: progressHandler)
                return StagedRepackSource(session: session, sourceLabel: resolvedURL.lastPathComponent)
            }

            if isDir.boolValue && ext == "app" {
                let session = try await lcRunOffMain { () throws -> LCPackageStagingSession in
                    let fm = FileManager.default
                    let sessionDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)
                    do {
                        let cleanName = LCPackageStagingManager.sanitizedStem(resolvedURL.deletingPathExtension().lastPathComponent)
                        let stagedAppURL = sessionDir.appendingPathComponent("\(cleanName).app", isDirectory: true)
                        try fm.copyItem(at: resolvedURL, to: stagedAppURL)
                        try lcSanitizeStagedAppBundle(at: stagedAppURL, unpatchExecutables: true, fileManager: fm)
                        return LCPackageStagingSession(
                            mode: .standaloneExport,
                            stagingRootURL: sessionDir,
                            stagedAppURL: stagedAppURL
                        )
                    } catch {
                        LCPackageStagingManager.unregisterActiveSession(sessionDir.lastPathComponent)
                        try? fm.removeItem(at: sessionDir)
                        throw error
                    }
                }
                return StagedRepackSource(session: session, sourceLabel: resolvedURL.lastPathComponent)
            }

            throw LCBinaryPatchError.invalidArgument(
                "ipa_repack_and_sign requires source_path to be an .ipa, .tipa, or .app bundle (got '\(resolvedURL.lastPathComponent)')."
            )
        }

        let app = try await lookupInstalledApp(bundleId: bundleId, name: name)
        let session = try await LCPackageStagingManager.stageInstalledApp(
            bundlePath: app.bundlePath,
            displayName: app.displayName,
            moduleFolder: app.moduleFolder
        )
        return StagedRepackSource(session: session, sourceLabel: "\(app.displayName) (\(app.bundleId))")
    }

    @MainActor
    private static func stageIPAOnMainActor(
        at ipaURL: URL,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> LCPackageStagingSession {
        try await LCAppInstaller.stageIPA(
            at: ipaURL,
            sourceIPAURLToDeleteOnFinish: nil
        ) { _, stage in
            progressHandler?("Staging IPA", stage)
        }
    }

    @MainActor
    private static func lookupInstalledApp(bundleId: String, name: String) async throws -> ResolvedInstalledAppInfo {
        guard !bundleId.isEmpty || !name.isEmpty else {
            throw LCBinaryPatchError.invalidArgument(
                "Provide either 'bundle_id', 'name', or 'source_path' to identify the target binary/app."
            )
        }
        let model = DataManager.shared.model
        guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
            throw LCBinaryPatchError.fileNotFound(
                "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample)"
            )
        }
        try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
            throw LCBinaryPatchError.fileNotFound("Installed app '\(app.displayName)' has no valid .app bundle path on disk.")
        }
        return ResolvedInstalledAppInfo(
            displayName: app.appInfo.displayName() ?? app.displayName,
            bundleId: app.bundleIdentifier,
            bundlePath: bundlePath,
            relativeBundlePath: app.appInfo.relativeBundlePath,
            moduleFolder: app.appInfo.moduleFolder
        )
    }

    /// Prompts for unlock if `url` resolves inside an installed LiveContainer `.app` bundle.
    static func requireUnlockedIfPathInsideInstalledApp(_ url: URL) async throws {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        let bundleRoots = [LCPath.bundlePath, LCPath.lcGroupBundlePath].map { root -> String in
            let p = root.resolvingSymlinksInPath().standardizedFileURL.path
            return p.hasSuffix("/") ? p : p + "/"
        }
        guard bundleRoots.contains(where: { canonical.hasPrefix($0) }) else {
            return
        }
        try await unlockInstalledAppContaining(canonicalPath: canonical)
    }

    @MainActor
    private static func findInstalledAppContaining(url: URL) -> ResolvedInstalledAppInfo? {
        let canonicalPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let model = DataManager.shared.model
        let allApps = model.apps + model.arm32EmuApps + model.hiddenApps
        for app in allApps {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else { continue }
            let canonicalBundle = URL(fileURLWithPath: bundlePath, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            let bundlePrefix = canonicalBundle.hasSuffix("/") ? canonicalBundle : canonicalBundle + "/"
            if canonicalPath == canonicalBundle || canonicalPath.hasPrefix(bundlePrefix) {
                return ResolvedInstalledAppInfo(
                    displayName: app.appInfo.displayName() ?? app.displayName,
                    bundleId: app.bundleIdentifier,
                    bundlePath: bundlePath,
                    relativeBundlePath: app.appInfo.relativeBundlePath,
                    moduleFolder: app.appInfo.moduleFolder
                )
            }
        }
        return nil
    }

    @MainActor
    private static func unlockInstalledAppContaining(canonicalPath: String) async throws {
        let model = DataManager.shared.model
        let allApps = model.apps + model.arm32EmuApps + model.hiddenApps
        for app in allApps {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else { continue }
            let canonicalBundle = URL(fileURLWithPath: bundlePath, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            let bundlePrefix = canonicalBundle.hasSuffix("/") ? canonicalBundle : canonicalBundle + "/"
            if canonicalPath == canonicalBundle || canonicalPath.hasPrefix(bundlePrefix) {
                try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
                return
            }
        }
    }

    @MainActor
    private static func validateInstalledAppReadyForMutation(bundleId: String, relativeBundlePath: String?) throws {
        let model = DataManager.shared.model
        if let app = findInstalledAppByIdentity(in: model, bundleId: bundleId, relativeBundlePath: relativeBundlePath) {
            try app.validateCanModifyBundleMetadata()
        }
    }

    @MainActor
    private static func resignInstalledApp(bundleId: String, relativeBundlePath: String?) async throws {
        let model = DataManager.shared.model
        guard let app = findInstalledAppByIdentity(in: model, bundleId: bundleId, relativeBundlePath: relativeBundlePath) else {
            throw LCBinaryPatchError.fileNotFound("Unable to re-locate installed app '\(bundleId)' for re-signing.")
        }
        try await app.forceResign()
    }

    @MainActor
    private static func findInstalledAppByIdentity(
        in model: SharedModel,
        bundleId: String,
        relativeBundlePath: String?
    ) -> LCAppModel? {
        let candidates = allInstalledApps(in: model)
        if let rel = relativeBundlePath, !rel.isEmpty,
           let byPath = candidates.first(where: { $0.appInfo.relativeBundlePath == rel }) {
            return byPath
        }
        return candidates.first(where: { $0.bundleIdentifier == bundleId })
    }

    @MainActor
    private static func allInstalledApps(in model: SharedModel) -> [LCAppModel] {
        var seen = Set<ObjectIdentifier>()
        var candidates: [LCAppModel] = []
        for app in model.apps where seen.insert(ObjectIdentifier(app)).inserted {
            candidates.append(app)
        }
        for app in model.arm32EmuApps where seen.insert(ObjectIdentifier(app)).inserted {
            candidates.append(app)
        }
        if model.isHiddenAppUnlocked {
            for app in model.hiddenApps where seen.insert(ObjectIdentifier(app)).inserted {
                candidates.append(app)
            }
        }
        return candidates
    }

    @MainActor
    private static func findInstalledApp(in model: SharedModel, bundleId: String, name: String) -> LCAppModel? {
        let candidates = allInstalledApps(in: model)
        if !bundleId.isEmpty {
            if let exact = candidates.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame }) {
                return exact
            }
            if let pathMatch = candidates.first(where: { $0.appInfo.relativeBundlePath?.caseInsensitiveCompare(bundleId) == .orderedSame }) {
                return pathMatch
            }
            let normalizedQuery = bundleId.hasSuffix(".app") ? String(bundleId.dropLast(4)) : bundleId
            if let folderMatch = candidates.first(where: { app in
                guard let rel = app.appInfo.relativeBundlePath else { return false }
                let stripped = rel.hasSuffix(".app") ? String(rel.dropLast(4)) : rel
                return stripped.caseInsensitiveCompare(normalizedQuery) == .orderedSame
            }) {
                return folderMatch
            }
            if let partial = candidates.first(where: { $0.bundleIdentifier.localizedCaseInsensitiveContains(bundleId) }) {
                return partial
            }
        }
        if !name.isEmpty {
            if let exact = candidates.first(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) {
                return exact
            }
            if let partial = candidates.first(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                return partial
            }
            if let bundleMatch = candidates.first(where: {
                $0.bundleIdentifier.caseInsensitiveCompare(name) == .orderedSame
                    || $0.bundleIdentifier.localizedCaseInsensitiveContains(name)
            }) {
                return bundleMatch
            }
        }
        return nil
    }

    /// Enforces strict canonical path containment within LiveContainer's allowed roots:
    /// `Documents/`, `Modules/`, `StudioProjects/`, `AppGroup/`, and `tmp/`.
    static func resolveAllowedLocalPath(_ rawPath: String, preferModules: Bool) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              !trimmed.hasPrefix("~") else {
            throw LCBinaryPatchError.unsafePath("Blocked unsafe path: '\(rawPath)'.")
        }

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
        let allowedRoots: [URL] = [
            LCPath.docPath,
            LCPath.modulePath,
            LCPath.studioProjectsPath,
            LCPath.lcGroupDocPath,
            LCPath.lcGroupModulePath,
            tempRoot
        ]
        let canonicalRoots = allowedRoots.map { url -> String in
            let p = url.resolvingSymlinksInPath().standardizedFileURL.path
            return p.hasSuffix("/") ? p : p + "/"
        }

        func verifyCanonicalContainment(_ candidateURL: URL) throws -> URL {
            let resolved = candidateURL.resolvingSymlinksInPath().standardizedFileURL
            let path = resolved.path
            for rootPrefix in canonicalRoots {
                let rootNoSlash = String(rootPrefix.dropLast())
                if path == rootNoSlash || path.hasPrefix(rootPrefix) {
                    return resolved
                }
            }
            throw LCBinaryPatchError.unsafePath(
                "Path '\(rawPath)' resolves outside allowed LiveContainer directories (Documents/, Modules/, StudioProjects/, AppGroup/, tmp/)."
            )
        }

        // Reject any '..' traversal component up-front.
        let pathComponents = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if pathComponents.contains("..") {
            throw LCBinaryPatchError.unsafePath("Path traversal ('..') is not allowed: '\(rawPath)'.")
        }

        if trimmed.hasPrefix("/") {
            let url = URL(fileURLWithPath: trimmed)
            return try verifyCanonicalContainment(url)
        }

        // Friendly root prefixes.
        let prefixMappings: [(prefix: String, roots: [URL])] = [
            ("Documents/", [LCPath.docPath]),
            ("PatchedIPAs/", [LCPath.docPath.appendingPathComponent(patchedIPAsFolderName, isDirectory: true)]),
            ("Modules/", [LCPath.modulePath, LCPath.lcGroupModulePath]),
            ("Tweaks/", [LCPath.modulePath, LCPath.lcGroupModulePath]),
            ("StudioProjects/", [LCPath.studioProjectsPath]),
            ("AppGroup/", [LCPath.lcGroupDocPath]),
            ("tmp/", [tempRoot])
        ]

        for mapping in prefixMappings {
            if trimmed.hasPrefix(mapping.prefix) {
                let sub = String(trimmed.dropFirst(mapping.prefix.count))
                guard !sub.isEmpty else {
                    throw LCBinaryPatchError.unsafePath("Path must point to a file or bundle inside \(mapping.prefix).")
                }
                for root in mapping.roots {
                    let candidate = root.appendingPathComponent(sub)
                    if fm.fileExists(atPath: candidate.path) {
                        return try verifyCanonicalContainment(candidate)
                    }
                }
                // Validate containment even if missing so callers get a clean "not found" rather than silent escape.
                return try verifyCanonicalContainment(mapping.roots[0].appendingPathComponent(sub))
            }
        }

        // Bare relative path: search allowed directories in deterministic priority order.
        let searchOrder: [URL] = preferModules
            ? [LCPath.modulePath, LCPath.lcGroupModulePath, LCPath.docPath, LCPath.studioProjectsPath, LCPath.lcGroupDocPath, tempRoot]
            : [LCPath.docPath, LCPath.docPath.appendingPathComponent(patchedIPAsFolderName, isDirectory: true), LCPath.modulePath, LCPath.lcGroupModulePath, LCPath.studioProjectsPath, LCPath.lcGroupDocPath, tempRoot]

        for root in searchOrder {
            let candidate = root.appendingPathComponent(trimmed)
            if fm.fileExists(atPath: candidate.path) {
                return try verifyCanonicalContainment(candidate)
            }
        }

        return try verifyCanonicalContainment(searchOrder[0].appendingPathComponent(trimmed))
    }

    private static func resolveBinaryInsideBundle(bundleURL: URL, relativePath: String?) throws -> URL {
        let fm = FileManager.default
        let canonicalBundle = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let bundlePrefix = canonicalBundle.path.hasSuffix("/") ? canonicalBundle.path : canonicalBundle.path + "/"

        guard let relativePath, !relativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            guard let mainExec = LCBoundedFileReader.resolveMachOExecutableURL(for: canonicalBundle) else {
                throw LCBinaryPatchError.fileNotFound("Unable to locate main Mach-O executable inside '\(canonicalBundle.lastPathComponent)'.")
            }
            let resolvedMain = mainExec.resolvingSymlinksInPath().standardizedFileURL
            guard resolvedMain.path.hasPrefix(bundlePrefix) else {
                throw LCBinaryPatchError.unsafePath("Main executable escapes bundle directory.")
            }
            return resolvedMain
        }

        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCBinaryPatchError.unsafePath("Unsafe binary_relative_path: '\(relativePath)'.")
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw LCBinaryPatchError.unsafePath("Unsafe binary_relative_path: '\(relativePath)'.")
        }

        var cursor = canonicalBundle
        for comp in components {
            cursor.appendPathComponent(comp)
            if let values = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw LCBinaryPatchError.unsafePath("Symlink component blocked in binary_relative_path: '\(relativePath)'.")
            }
        }

        let resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(bundlePrefix) else {
            throw LCBinaryPatchError.unsafePath("binary_relative_path escapes bundle: '\(relativePath)'.")
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            throw LCBinaryPatchError.fileNotFound("Binary not found at '\(relativePath)' inside '\(canonicalBundle.lastPathComponent)'.")
        }
        if isDir.boolValue {
            guard let resolvedExec = LCBoundedFileReader.resolveMachOExecutableURL(for: resolved) else {
                throw LCBinaryPatchError.fileNotFound("Directory '\(relativePath)' does not contain a Mach-O executable.")
            }
            let canonicalExec = resolvedExec.resolvingSymlinksInPath().standardizedFileURL
            guard canonicalExec.path.hasPrefix(bundlePrefix) else {
                throw LCBinaryPatchError.unsafePath("Resolved executable escapes bundle: '\(relativePath)'.")
            }
            return canonicalExec
        }
        return resolved
    }

    private static func resolveSafeSingleFileInsideDirectory(rootURL: URL, filename: String) throws -> URL {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCBinaryPatchError.unsafePath("Invalid filename: '\(filename)'.")
        }

        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        let candidate = canonicalRoot.appendingPathComponent(trimmed)
        if let vals = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]),
           vals.isSymbolicLink == true {
            throw LCBinaryPatchError.unsafePath("Refusing to operate on symbolic link: '\(filename)'.")
        }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(rootPrefix) else {
            throw LCBinaryPatchError.unsafePath("Filename resolves outside target directory: '\(filename)'.")
        }
        return resolved
    }

    static func locateAppBundleInExtractedIPA(rootDir: URL, fileManager fm: FileManager) throws -> URL {
        let directPayload = rootDir.appendingPathComponent("Payload", isDirectory: true)
        let payloadDir: URL
        if fm.fileExists(atPath: directPayload.path) {
            payloadDir = directPayload
        } else {
            let topItems = (try? fm.contentsOfDirectory(
                at: rootDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            let candidates = topItems.filter { item in
                item.lastPathComponent != "__MACOSX"
                    && ((try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)
                    && fm.fileExists(atPath: item.appendingPathComponent("Payload", isDirectory: true).path)
            }
            guard candidates.count == 1, let rescued = candidates.first else {
                throw LCBinaryPatchError.fileNotFound("No Payload/*.app bundle found inside IPA archive.")
            }
            payloadDir = rescued.appendingPathComponent("Payload", isDirectory: true)
        }

        let payloadItems = try fm.contentsOfDirectory(
            at: payloadDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
        guard let appURL = payloadItems.first(where: { item in
            let name = item.lastPathComponent
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return !name.hasPrefix("._")
                && name.hasSuffix(".app")
                && vals?.isDirectory == true
                && vals?.isSymbolicLink != true
        }) else {
            throw LCBinaryPatchError.fileNotFound("No .app bundle found inside Payload/.")
        }
        return appURL
    }

    // MARK: - Argument Parsers

    private static func isPresentArgument(_ value: LCJSONValue?) -> Bool {
        guard let value else { return false }
        switch value {
        case .null:
            return false
        case .string(let str):
            return !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return true
        }
    }

    static func parseFlexibleAddress(
        _ value: LCJSONValue,
        fieldName: String,
        defaultHex: Bool
    ) throws -> UInt64 {
        if let intVal = value.intValue {
            guard intVal >= 0 else {
                throw LCBinaryPatchError.invalidArgument("\(fieldName) must be non-negative.")
            }
            return UInt64(intVal)
        }
        guard let rawStr = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawStr.isEmpty else {
            throw LCBinaryPatchError.invalidArgument("Invalid \(fieldName) value.")
        }
        let cleaned = rawStr.replacingOccurrences(of: "_", with: "")
        if cleaned.hasPrefix("0x") || cleaned.hasPrefix("0X") {
            let hexPart = String(cleaned.dropFirst(2))
            guard !hexPart.isEmpty, let parsed = UInt64(hexPart, radix: 16) else {
                throw LCBinaryPatchError.invalidArgument("Invalid hex \(fieldName): '\(rawStr)'.")
            }
            return parsed
        }
        let hasHexLetters = cleaned.unicodeScalars.contains { scalar in
            (scalar.value >= 65 && scalar.value <= 70) || (scalar.value >= 97 && scalar.value <= 102)
        }
        if defaultHex || hasHexLetters {
            guard let parsed = UInt64(cleaned, radix: 16) else {
                throw LCBinaryPatchError.invalidArgument("Invalid hex \(fieldName): '\(rawStr)'.")
            }
            return parsed
        }
        guard let parsed = UInt64(cleaned, radix: 10) else {
            throw LCBinaryPatchError.invalidArgument("Invalid integer \(fieldName): '\(rawStr)'.")
        }
        return parsed
    }

    private static func parsePatchSpecs(from rawArray: [LCJSONValue]) throws -> [LCMachOBinaryEngine.PatchSpec] {
        var specs: [LCMachOBinaryEngine.PatchSpec] = []
        specs.reserveCapacity(rawArray.count)
        for (idx, item) in rawArray.enumerated() {
            guard let obj = item.objectValue else {
                throw LCBinaryPatchError.invalidArgument("Patch #\(idx + 1) must be an object.")
            }
            specs.append(try parseSinglePatchSpec(obj, index: idx))
        }
        return specs
    }

    private static func parseScopedBinaryPatchRequests(_ rawArray: [LCJSONValue]?) throws -> [ScopedBinaryPatchRequest] {
        guard let rawArray, !rawArray.isEmpty else { return [] }
        var out: [ScopedBinaryPatchRequest] = []
        out.reserveCapacity(rawArray.count)
        for (idx, item) in rawArray.enumerated() {
            guard let obj = item.objectValue else {
                throw LCBinaryPatchError.invalidArgument("binary_patches[\(idx)] must be an object.")
            }
            let rel = obj["binary_relative_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let uuid = obj["expected_uuid"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let spec = try parseSinglePatchSpec(obj, index: idx)
            out.append(ScopedBinaryPatchRequest(
                binaryRelativePath: (rel?.isEmpty == false) ? rel : nil,
                expectedUUID: (uuid?.isEmpty == false) ? uuid : nil,
                spec: spec
            ))
        }
        return out
    }

    private static func parseSinglePatchSpec(
        _ obj: [String: LCJSONValue],
        index: Int
    ) throws -> LCMachOBinaryEngine.PatchSpec {
        let label = obj["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasVM = isPresentArgument(obj["vmaddr"])
        let hasOff = isPresentArgument(obj["file_offset"])
        guard hasVM != hasOff else {
            throw LCBinaryPatchError.invalidArgument(
                "Patch #\(index + 1) must specify exactly one of 'vmaddr' or 'file_offset'."
            )
        }
        let target: LCMachOBinaryEngine.PatchAddress
        if hasVM, let rawVM = obj["vmaddr"] {
            target = .vmaddr(try parseFlexibleAddress(rawVM, fieldName: "patches[\(index)].vmaddr", defaultHex: true))
        } else {
            target = .fileOffset(try parseFlexibleAddress(obj["file_offset"]!, fieldName: "patches[\(index)].file_offset", defaultHex: false))
        }

        let expectedBytes: [UInt8]?
        if let rawExp = obj["expected_hex"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawExp.isEmpty {
            expectedBytes = try LCMachOBinaryEngine.parseHexBytes(rawExp)
        } else {
            expectedBytes = nil
        }

        let rawPatchHex = obj["patch_hex"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawPreset = obj["preset"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAsm = obj["asm"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasHex = (rawPatchHex?.isEmpty == false)
        let hasPreset = (rawPreset?.isEmpty == false)
        let hasAsm = (rawAsm?.isEmpty == false)
        let specifiedCount = (hasHex ? 1 : 0) + (hasPreset ? 1 : 0) + (hasAsm ? 1 : 0)
        guard specifiedCount == 1 else {
            throw LCBinaryPatchError.invalidArgument(
                "Patch #\(index + 1) must specify exactly one of 'patch_hex', 'preset', or 'asm'."
            )
        }

        let patchBytes: [UInt8]
        let asmSource: String?
        if let hexStr = rawPatchHex, !hexStr.isEmpty {
            patchBytes = try LCMachOBinaryEngine.parseHexBytes(hexStr)
            asmSource = nil
        } else if let presetStr = rawPreset, !presetStr.isEmpty {
            patchBytes = try LCMachOBinaryEngine.resolvePresetBytes(presetStr)
            asmSource = nil
        } else if let asmStr = rawAsm, !asmStr.isEmpty {
            // Assembled and round-trip verified at exact translated vmaddr inside LCMachOBinaryEngine.applyPatches.
            patchBytes = []
            asmSource = asmStr
        } else {
            throw LCBinaryPatchError.invalidArgument("Patch #\(index + 1) has empty patch bytes.")
        }

        return LCMachOBinaryEngine.PatchSpec(
            label: (label?.isEmpty == false) ? label : nil,
            address: target,
            expectedBytes: expectedBytes,
            patchBytes: patchBytes,
            asmSource: asmSource
        )
    }

    private static func parseModuleInjectionRequests(_ rawArray: [LCJSONValue]?) throws -> [ModuleInjectionRequest] {
        guard let rawArray, !rawArray.isEmpty else { return [] }
        var requests: [ModuleInjectionRequest] = []
        for (idx, item) in rawArray.enumerated() {
            let rawPath: String
            let weakLink: Bool
            let injectIntoExtensions: Bool
            if let str = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !str.isEmpty {
                rawPath = str
                weakLink = false
                injectIntoExtensions = false
            } else if let obj = item.objectValue,
                      let str = obj["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !str.isEmpty {
                rawPath = str
                weakLink = obj["weak_link"]?.boolValue ?? false
                injectIntoExtensions = obj["inject_into_extensions"]?.boolValue ?? false
            } else {
                throw LCBinaryPatchError.invalidArgument(
                    "inject_modules[\(idx)] must be a non-empty path string or an object with 'path'."
                )
            }

            let resolvedURL = try resolveAllowedLocalPath(rawPath, preferModules: true)
            guard FileManager.default.fileExists(atPath: resolvedURL.path) else {
                throw LCBinaryPatchError.fileNotFound("Module not found: '\(rawPath)'.")
            }
            requests.append(ModuleInjectionRequest(
                url: resolvedURL,
                sourceLabel: rawPath,
                weakLink: weakLink,
                injectIntoExtensions: injectIntoExtensions
            ))
        }
        return requests
    }

    private static func parseMachOEditRequests(_ rawArray: [LCJSONValue]?) throws -> [MachOEditRequest] {
        guard let rawArray, !rawArray.isEmpty else { return [] }
        var requests: [MachOEditRequest] = []
        for (idx, item) in rawArray.enumerated() {
            guard let obj = item.objectValue,
                  let action = obj["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !action.isEmpty else {
                throw LCBinaryPatchError.invalidArgument("macho_edits[\(idx)] must be an object with 'action'.")
            }
            let rel = obj["binary_relative_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = obj["path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? obj["new_install_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let oldPath = obj["old_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let newPath = obj["new_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let weakLink = obj["weak_link"]?.boolValue ?? false
            requests.append(MachOEditRequest(
                binaryRelativePath: (rel?.isEmpty == false) ? rel : nil,
                action: action,
                path: (path?.isEmpty == false) ? path : nil,
                oldPath: (oldPath?.isEmpty == false) ? oldPath : nil,
                newPath: (newPath?.isEmpty == false) ? newPath : nil,
                weakLink: weakLink
            ))
        }
        return requests
    }

    private static func matchComponents(query: String, in components: [LCPackageComponentItem]) -> [LCPackageComponentItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // Exact ID, relative path, name, or load command match first.
        let exact = components.filter { item in
            item.id.caseInsensitiveCompare(trimmed) == .orderedSame
                || item.name.caseInsensitiveCompare(trimmed) == .orderedSame
                || (item.bundleRelativePath?.caseInsensitiveCompare(trimmed) == .orderedSame)
                || (item.loadCommandPath?.caseInsensitiveCompare(trimmed) == .orderedSame)
                || item.loadCommandAliases.contains { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        }
        if !exact.isEmpty {
            return exact
        }

        // Stem match (e.g. "Foo" matching "Foo.framework" or "Foo.dylib").
        return components.filter { item in
            let stem = (item.name as NSString).deletingPathExtension
            return !stem.isEmpty && stem.caseInsensitiveCompare(trimmed) == .orderedSame
        }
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

    // MARK: - General Formatting, Streaming SHA-256 & Progress Helpers

    private static func emitProgress(
        _ handler: (@MainActor @Sendable (String, String) -> Void)?,
        stage: String,
        detail: String
    ) async {
        guard let handler else { return }
        await MainActor.run {
            handler(stage, detail)
        }
    }

    private static func lcRunOffMainNoThrow<T: Sendable>(
        _ operation: @escaping @Sendable () -> T
    ) async -> T {
        await Task.detached(priority: .userInitiated) {
            operation()
        }.value
    }

    private static func computeStreamingSHA256(of url: URL) throws -> String {
        let reader = try LCBoundedFileReader(url: url)
        var hasher = SHA256()
        var offset: UInt64 = 0
        while offset < reader.fileSize {
            let remaining = reader.fileSize - offset
            let chunkLen = Int(min(UInt64(sha256ChunkSize), remaining))
            let chunk = try reader.readData(offset: offset, count: chunkLen)
            hasher.update(data: chunk)
            offset &+= UInt64(chunkLen)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func formatByteInspection(
        title: String,
        data: Data,
        baseVMAddr: UInt64?,
        sliceOffset: UInt64,
        absoluteFileOffset: UInt64,
        segmentName: String?,
        sectionName: String?,
        isEncrypted: Bool
    ) -> String {
        var lines: [String] = []
        let bytes = [UInt8](data)
        let vmStr = baseVMAddr.map { hex64($0) } ?? "unmapped"
        let segSect: String
        if let seg = segmentName, let sect = sectionName {
            segSect = "\(seg),\(sect)"
        } else if let seg = segmentName {
            segSect = seg
        } else {
            segSect = "unmapped"
        }

        lines.append("\(title) (\(bytes.count) bytes):")
        lines.append("  vmaddr=\(vmStr) | slice_offset=\(hex64(sliceOffset)) | file_offset=\(hex64(absoluteFileOffset)) | region=\(segSect)")
        if isEncrypted {
            lines.append("  WARNING: Binary has cryptid != 0; dumped bytes may be FairPlay ciphertext.")
        }
        lines.append("  Hex: \(LCMachOBinaryEngine.formatHex(bytes))")

        // 16-byte rows hex + ASCII
        var rowOffset = 0
        while rowOffset < bytes.count {
            let rowEnd = min(rowOffset + 16, bytes.count)
            let slice = Array(bytes[rowOffset..<rowEnd])
            let addrLabel = baseVMAddr.map { hex64($0 &+ UInt64(rowOffset)) } ?? hex64(sliceOffset &+ UInt64(rowOffset))
            let hexPart = slice.map { String(format: "%02x", $0) }.joined(separator: " ")
                .padding(toLength: 47, withPad: " ", startingAt: 0)
            let asciiPart = slice.map { b -> Character in
                (b >= 0x20 && b <= 0x7E) ? Character(UnicodeScalar(b)) : "."
            }
            lines.append("  \(addrLabel): \(hexPart)  |\(String(asciiPart))|")
            rowOffset += 16
        }

        // Lightweight ARM64 instruction summary (4-byte words)
        if bytes.count >= 4 {
            lines.append("  ARM64 Instruction Summary:")
            var insnOffset = 0
            while insnOffset + 4 <= bytes.count {
                let word = readLE32(bytes, at: insnOffset)
                let pc = baseVMAddr.map { $0 &+ UInt64(insnOffset) } ?? (sliceOffset &+ UInt64(insnOffset))
                let wordHex = String(format: "%02x %02x %02x %02x", bytes[insnOffset], bytes[insnOffset + 1], bytes[insnOffset + 2], bytes[insnOffset + 3])
                let disasm = LCMachOBinaryEngine.disassembleARM64Instruction(word, pc: pc)
                lines.append("    \(hex64(pc)) (+\(String(format: "0x%02x", insnOffset))): \(wordHex)   \(disasm)")
                insnOffset += 4
            }
            if insnOffset < bytes.count {
                let tail = Array(bytes[insnOffset..<bytes.count])
                lines.append("    (trailing \(tail.count) byte(s): \(LCMachOBinaryEngine.formatHex(tail)))")
            }
        }

        return lines.joined(separator: "\n")
    }

    private static func formatProt(_ prot: UInt32) -> String {
        let r = (prot & 1) != 0 ? "r" : "-"
        let w = (prot & 2) != 0 ? "w" : "-"
        let x = (prot & 4) != 0 ? "x" : "-"
        return r + w + x
    }

    private static func hex64(_ value: UInt64) -> String {
        String(format: "0x%llx", value)
    }

    private static func hex32(_ value: UInt32) -> String {
        String(format: "0x%x", value)
    }

    private static func readLE32(_ bytes: [UInt8], at index: Int) -> UInt32 {
        UInt32(bytes[index])
            | (UInt32(bytes[index + 1]) << 8)
            | (UInt32(bytes[index + 2]) << 16)
            | (UInt32(bytes[index + 3]) << 24)
    }

    private static func schema(
        properties: [String: LCJSONValue],
        required: [String]
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func truncateOutput(_ text: String, limit: Int = maxOutputChars) -> String {
        guard text.count > limit else { return text }
        let kept = String(text.prefix(limit))
        return "\(kept)\n… [truncated \(text.count - limit) chars]"
    }
}

// MARK: - Errors

enum LCBinaryPatchError: LocalizedError, Sendable {
    case invalidArgument(String)
    case unsafePath(String)
    case fileNotFound(String)
    case invalidMachO(String)
    case encryptedBinary(cryptid: UInt32)
    case uuidMismatch(expected: String, actual: String)
    case outOfBounds(String)
    case verificationFailed(String)
    case backupNotFound(String)
    case machOEditFailed(String)
    case signingFailed(String)
    case ioFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArgument(let msg): return msg
        case .unsafePath(let msg): return msg
        case .fileNotFound(let msg): return msg
        case .invalidMachO(let msg): return "Invalid Mach-O: \(msg)"
        case .encryptedBinary(let cryptid):
            return "Aborted: Mach-O binary is FairPlay encrypted (LC_ENCRYPTION_INFO_64 cryptid=\(cryptid)). Encrypted code cannot be patched directly."
        case .uuidMismatch(let expected, let actual):
            return "Aborted (zero bytes modified): LC_UUID mismatch — expected '\(expected)', found '\(actual)'."
        case .outOfBounds(let msg): return "Address/offset out of bounds: \(msg)"
        case .verificationFailed(let msg): return "Patch verification failed (aborted atomically with zero writes): \(msg)"
        case .backupNotFound(let name): return "No .lc_patch_backup found for '\(name)'."
        case .machOEditFailed(let msg): return "Mach-O load-command edit failed: \(msg)"
        case .signingFailed(let msg): return "Signing failed: \(msg)"
        case .ioFailed(let msg): return "I/O error: \(msg)"
        }
    }
}

// MARK: - Pure Swift 6 Mach-O 64-bit / FAT Engine, ARM64 Disassembler & Atomic Patcher

enum LCMachOBinaryEngine {
    // Mach-O magics & CPU constants
    private static let mhMagic64: UInt32 = 0xFEEDFACF
    private static let fatMagicBE: UInt32 = 0xCAFEBABE
    private static let fatMagic64BE: UInt32 = 0xCAFEBABF
    private static let cpuTypeARM64: UInt32 = 0x0100000C
    private static let cpuTypeARM64_32: UInt32 = 0x0200000C
    private static let cpuTypeX86_64: UInt32 = 0x01000007
    private static let cpuTypeARM: UInt32 = 12
    private static let cpuSubtypeMask: UInt32 = 0x00FFFFFF

    // Load command constants
    private static let lcSegment64: UInt32 = 0x19
    private static let lcUUID: UInt32 = 0x1B
    private static let lcCodeSignature: UInt32 = 0x1D
    private static let lcEncryptionInfo: UInt32 = 0x21
    private static let lcEncryptionInfo64: UInt32 = 0x2C
    private static let lcLoadDylib: UInt32 = 0x0C
    private static let lcIdDylib: UInt32 = 0x0D
    private static let lcLoadWeakDylib: UInt32 = 0x80000018
    private static let lcRPath: UInt32 = 0x8000001C
    private static let lcReexportDylib: UInt32 = 0x8000001F
    private static let lcLazyLoadDylib: UInt32 = 0x20
    private static let lcLoadUpwardDylib: UInt32 = 0x80000023
    private static let lcMain: UInt32 = 0x80000028

    private static let maxFatSlices: UInt32 = 64
    private static let maxLoadCommands: UInt32 = 8192
    private static let maxSectionsPerSegment: UInt32 = 1024

    struct FatSliceInfo: Sendable {
        let cputype: UInt32
        let cpusubtype: UInt32
        let architectureName: String
        let offset: UInt64
        let size: UInt64
    }

    struct SectionInfo: Sendable {
        let sectname: String
        let segname: String
        let addr: UInt64
        let size: UInt64
        let offset: UInt32
    }

    struct SegmentInfo: Sendable {
        let name: String
        let vmaddr: UInt64
        let vmsize: UInt64
        let fileoff: UInt64
        let filesize: UInt64
        let maxprot: UInt32
        let initprot: UInt32
        let sections: [SectionInfo]
    }

    struct EncryptionInfo: Sendable {
        let cryptoff: UInt64
        let cryptsize: UInt64
        let cryptid: UInt32
    }

    struct CodeSignatureInfo: Sendable {
        let dataoff: UInt64
        let datasize: UInt64
    }

    struct DylibInfo: Sendable {
        let kind: String
        let path: String
    }

    struct TranslatedLocation: Sendable {
        let vmaddr: UInt64?
        let sliceRelativeOffset: UInt64
        let absoluteFileOffset: UInt64
        let segmentName: String?
        let sectionName: String?
        let interpretedAsAbsoluteFatOffset: Bool
    }

    struct ParsedMachO: Sendable {
        let fileSize: UInt64
        let isFat: Bool
        let fatSlices: [FatSliceInfo]
        let sliceOffset: UInt64
        let sliceSize: UInt64
        let cputype: UInt32
        let cpusubtype: UInt32
        let architectureName: String
        let filetype: UInt32
        let fileTypeName: String
        let ncmds: UInt32
        let sizeofcmds: UInt32
        let flags: UInt32
        let uuid: String?
        let encryptionInfo: EncryptionInfo?
        let codeSignature: CodeSignatureInfo?
        let mainEntryOffset: UInt64?
        let segments: [SegmentInfo]
        let dylibID: String?
        let dylibs: [DylibInfo]
        let rpaths: [String]

        var isEncrypted: Bool {
            (encryptionInfo?.cryptid ?? 0) != 0
        }

        func translateVMAddr(_ vmaddr: UInt64) throws -> TranslatedLocation {
            for seg in segments {
                let (vmEnd, vmOverflow) = seg.vmaddr.addingReportingOverflow(seg.vmsize)
                guard !vmOverflow else { continue }
                if vmaddr >= seg.vmaddr && vmaddr < vmEnd {
                    let delta = vmaddr - seg.vmaddr
                    guard seg.filesize > 0 && delta < seg.filesize else {
                        throw LCBinaryPatchError.outOfBounds(
                            "vmaddr \(String(format: "0x%llx", vmaddr)) falls inside zerofill/unbacked region of segment \(seg.name) (filesize=\(String(format: "0x%llx", seg.filesize)))."
                        )
                    }
                    let (sliceRel, relOv) = seg.fileoff.addingReportingOverflow(delta)
                    guard !relOv, sliceRel < sliceSize else {
                        throw LCBinaryPatchError.outOfBounds("Computed slice offset overflows slice bounds for vmaddr \(String(format: "0x%llx", vmaddr)).")
                    }
                    let (absOff, absOv) = sliceOffset.addingReportingOverflow(sliceRel)
                    guard !absOv, absOff < sliceOffset &+ sliceSize else {
                        throw LCBinaryPatchError.outOfBounds("Computed file offset overflows file bounds for vmaddr \(String(format: "0x%llx", vmaddr)).")
                    }
                    let sect = seg.sections.first { s in
                        let (sEnd, ov) = s.addr.addingReportingOverflow(s.size)
                        return !ov && vmaddr >= s.addr && vmaddr < sEnd
                    }
                    return TranslatedLocation(
                        vmaddr: vmaddr,
                        sliceRelativeOffset: sliceRel,
                        absoluteFileOffset: absOff,
                        segmentName: seg.name,
                        sectionName: sect?.sectname,
                        interpretedAsAbsoluteFatOffset: false
                    )
                }
            }
            throw LCBinaryPatchError.outOfBounds(
                "vmaddr \(String(format: "0x%llx", vmaddr)) does not fall inside any LC_SEGMENT_64."
            )
        }

        func fileOffsetToVMAddr(_ sliceRelativeOffset: UInt64) -> UInt64? {
            for seg in segments where seg.filesize > 0 {
                let (fEnd, ov) = seg.fileoff.addingReportingOverflow(seg.filesize)
                if !ov && sliceRelativeOffset >= seg.fileoff && sliceRelativeOffset < fEnd {
                    let delta = sliceRelativeOffset - seg.fileoff
                    let (vm, vmOv) = seg.vmaddr.addingReportingOverflow(delta)
                    if !vmOv {
                        return vm
                    }
                }
            }
            return nil
        }

        func resolveInputFileOffset(_ rawOffset: UInt64) throws -> TranslatedLocation {
            let sliceRel: UInt64
            let absOff: UInt64
            let interpretedAsAbs: Bool

            if rawOffset < sliceSize {
                let (abs, ov) = sliceOffset.addingReportingOverflow(rawOffset)
                guard !ov, abs < fileSize else {
                    throw LCBinaryPatchError.outOfBounds("Offset \(String(format: "0x%llx", rawOffset)) overflows file size.")
                }
                sliceRel = rawOffset
                absOff = abs
                interpretedAsAbs = false
            } else if isFat && rawOffset >= sliceOffset && rawOffset < (sliceOffset &+ sliceSize) {
                sliceRel = rawOffset - sliceOffset
                absOff = rawOffset
                interpretedAsAbs = true
            } else {
                throw LCBinaryPatchError.outOfBounds(
                    "file_offset \(String(format: "0x%llx", rawOffset)) is outside ARM64 slice bounds (slice_size=\(String(format: "0x%llx", sliceSize)))."
                )
            }

            var matchedSeg: String? = nil
            var matchedSect: String? = nil
            var matchedVM: UInt64? = nil
            for seg in segments where seg.filesize > 0 {
                let (fEnd, ov) = seg.fileoff.addingReportingOverflow(seg.filesize)
                if !ov && sliceRel >= seg.fileoff && sliceRel < fEnd {
                    matchedSeg = seg.name
                    let delta = sliceRel - seg.fileoff
                    let (vm, vmOv) = seg.vmaddr.addingReportingOverflow(delta)
                    if !vmOv {
                        matchedVM = vm
                        matchedSect = seg.sections.first { s in
                            let (sEnd, sOv) = s.addr.addingReportingOverflow(s.size)
                            return !sOv && vm >= s.addr && vm < sEnd
                        }?.sectname
                    }
                    break
                }
            }

            return TranslatedLocation(
                vmaddr: matchedVM,
                sliceRelativeOffset: sliceRel,
                absoluteFileOffset: absOff,
                segmentName: matchedSeg,
                sectionName: matchedSect,
                interpretedAsAbsoluteFatOffset: interpretedAsAbs
            )
        }
    }

    enum PatchAddress: Sendable {
        case vmaddr(UInt64)
        case fileOffset(UInt64)
    }

    struct PatchSpec: Sendable {
        let label: String?
        let address: PatchAddress
        let expectedBytes: [UInt8]?
        let patchBytes: [UInt8]
        let asmSource: String?

        init(
            label: String?,
            address: PatchAddress,
            expectedBytes: [UInt8]?,
            patchBytes: [UInt8],
            asmSource: String? = nil
        ) {
            self.label = label
            self.address = address
            self.expectedBytes = expectedBytes
            self.patchBytes = patchBytes
            self.asmSource = asmSource
        }
    }

    struct AppliedPatchEntry: Sendable {
        let label: String?
        let vmaddr: UInt64?
        let sliceRelativeOffset: UInt64
        let absoluteFileOffset: UInt64
        let sectionName: String?
        let originalBytes: [UInt8]
        let patchedBytes: [UInt8]
        let asmSource: String?
    }

    struct PatchTransactionResult: Sendable {
        let architectureName: String
        let isFat: Bool
        let sliceOffset: UInt64
        let uuid: String?
        let beforeSHA256: String
        let afterSHA256: String?
        let backupURL: URL?
        let createdNewBackup: Bool
        let entries: [AppliedPatchEntry]
    }

    struct PatternMatch: Sendable {
        let vmaddr: UInt64
        let sliceRelativeOffset: UInt64
        let absoluteFileOffset: UInt64
        let sectionName: String?
        let previewBytes: [UInt8]
    }

    struct PatternSearchResult: Sendable {
        let matches: [PatternMatch]
        let reachedCap: Bool
    }

    // MARK: - Mach-O 64-bit & FAT Parser

    static func parseMachO(at url: URL) throws -> ParsedMachO {
        let reader = try LCBoundedFileReader(url: url)
        let fileSize = reader.fileSize
        guard fileSize >= 32 else {
            throw LCBinaryPatchError.invalidMachO("File is too small (\(fileSize) bytes) to be a 64-bit Mach-O.")
        }

        let first4 = try reader.readData(offset: 0, count: 4)
        let magicLE = readUInt32LE(first4, at: 0)
        let magicBE = readUInt32BE(first4, at: 0)

        var isFat = false
        var fatSlices: [FatSliceInfo] = []
        var selectedSliceOffset: UInt64 = 0
        var selectedSliceSize: UInt64 = fileSize

        if magicBE == fatMagicBE || magicBE == fatMagic64BE {
            isFat = true
            let isFat64 = (magicBE == fatMagic64BE)
            let headerData = try reader.readData(offset: 0, count: 8)
            let nfat = readUInt32BE(headerData, at: 4)
            guard nfat >= 1 && nfat <= maxFatSlices else {
                throw LCBinaryPatchError.invalidMachO("Invalid FAT slice count (\(nfat)).")
            }

            let archEntrySize = isFat64 ? 32 : 20
            let tableBytes = Int(nfat) * archEntrySize
            guard UInt64(8 + tableBytes) <= fileSize else {
                throw LCBinaryPatchError.invalidMachO("FAT arch table exceeds file size.")
            }
            let tableData = try reader.readData(offset: 8, count: tableBytes)
            for i in 0..<Int(nfat) {
                let base = i * archEntrySize
                let cputype = readUInt32BE(tableData, at: base)
                let cpusubtype = readUInt32BE(tableData, at: base + 4)
                let sliceOff: UInt64
                let sliceLen: UInt64
                if isFat64 {
                    sliceOff = readUInt64BE(tableData, at: base + 8)
                    sliceLen = readUInt64BE(tableData, at: base + 16)
                } else {
                    sliceOff = UInt64(readUInt32BE(tableData, at: base + 8))
                    sliceLen = UInt64(readUInt32BE(tableData, at: base + 12))
                }
                let (end, ov) = sliceOff.addingReportingOverflow(sliceLen)
                guard !ov, end <= fileSize, sliceLen >= 32 else {
                    continue
                }
                fatSlices.append(FatSliceInfo(
                    cputype: cputype,
                    cpusubtype: cpusubtype,
                    architectureName: architectureName(cputype: cputype, cpusubtype: cpusubtype),
                    offset: sliceOff,
                    size: sliceLen
                ))
            }

            guard !fatSlices.isEmpty else {
                throw LCBinaryPatchError.invalidMachO("FAT binary contains no valid slices within file bounds.")
            }

            // Prefer standard arm64 (subtype 0), then any arm64 (e.g. arm64e), then first 64-bit Mach-O slice.
            let chosen: FatSliceInfo? =
                fatSlices.first(where: { $0.cputype == cpuTypeARM64 && ($0.cpusubtype & cpuSubtypeMask) == 0 })
                ?? fatSlices.first(where: { $0.cputype == cpuTypeARM64 })
                ?? fatSlices.first(where: { slice in
                    guard let m = try? reader.readData(offset: slice.offset, count: 4) else { return false }
                    return readUInt32LE(m, at: 0) == mhMagic64
                })

            guard let chosen else {
                throw LCBinaryPatchError.invalidMachO("FAT binary has no 64-bit Mach-O slice.")
            }
            selectedSliceOffset = chosen.offset
            selectedSliceSize = chosen.size
        } else if magicLE != mhMagic64 {
            throw LCBinaryPatchError.invalidMachO(
                "Unsupported Mach-O magic \(String(format: "0x%08x", magicLE)) (expected 64-bit Mach-O 0xfeedfacf or FAT)."
            )
        }

        // Parse 32-byte mach_header_64 at selectedSliceOffset.
        let mhData = try reader.readData(offset: selectedSliceOffset, count: 32)
        let sliceMagic = readUInt32LE(mhData, at: 0)
        guard sliceMagic == mhMagic64 else {
            throw LCBinaryPatchError.invalidMachO(
                "Selected slice at \(String(format: "0x%llx", selectedSliceOffset)) is not 64-bit little-endian Mach-O (magic=\(String(format: "0x%08x", sliceMagic)))."
            )
        }

        let cputype = readUInt32LE(mhData, at: 4)
        let cpusubtype = readUInt32LE(mhData, at: 8)
        let filetype = readUInt32LE(mhData, at: 12)
        let ncmds = readUInt32LE(mhData, at: 16)
        let sizeofcmds = readUInt32LE(mhData, at: 20)
        let flags = readUInt32LE(mhData, at: 24)

        guard ncmds <= maxLoadCommands else {
            throw LCBinaryPatchError.invalidMachO("Excessive ncmds (\(ncmds)).")
        }
        let (cmdsEndRel, cmdsOv) = UInt64(32).addingReportingOverflow(UInt64(sizeofcmds))
        guard !cmdsOv, cmdsEndRel <= selectedSliceSize else {
            throw LCBinaryPatchError.invalidMachO("Load commands (sizeofcmds=\(sizeofcmds)) exceed slice size (\(selectedSliceSize)).")
        }

        let lcData = sizeofcmds > 0
            ? try reader.readData(offset: selectedSliceOffset + 32, count: Int(sizeofcmds))
            : Data()

        var uuidStr: String? = nil
        var encryptionInfo: EncryptionInfo? = nil
        var codeSignature: CodeSignatureInfo? = nil
        var mainEntryOffset: UInt64? = nil
        var segments: [SegmentInfo] = []
        var dylibID: String? = nil
        var dylibs: [DylibInfo] = []
        var rpaths: [String] = []

        var cursor = 0
        for _ in 0..<ncmds {
            guard cursor + 8 <= lcData.count else { break }
            let cmd = readUInt32LE(lcData, at: cursor)
            let cmdsize = Int(readUInt32LE(lcData, at: cursor + 4))
            guard cmdsize >= 8, cursor + cmdsize <= lcData.count else {
                throw LCBinaryPatchError.invalidMachO("Malformed load command (cmd=\(String(format: "0x%x", cmd)), cmdsize=\(cmdsize)) at offset \(cursor).")
            }

            switch cmd {
            case lcUUID:
                if cmdsize >= 24 {
                    var b = [UInt8](repeating: 0, count: 16)
                    for i in 0..<16 {
                        b[i] = lcData[cursor + 8 + i]
                    }
                    let u = UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
                    uuidStr = u.uuidString
                }

            case lcEncryptionInfo64, lcEncryptionInfo:
                if cmdsize >= 20 {
                    let cryptoff = UInt64(readUInt32LE(lcData, at: cursor + 8))
                    let cryptsize = UInt64(readUInt32LE(lcData, at: cursor + 12))
                    let cryptid = readUInt32LE(lcData, at: cursor + 16)
                    encryptionInfo = EncryptionInfo(cryptoff: cryptoff, cryptsize: cryptsize, cryptid: cryptid)
                }

            case lcCodeSignature:
                if cmdsize >= 16 {
                    let dataoff = UInt64(readUInt32LE(lcData, at: cursor + 8))
                    let datasize = UInt64(readUInt32LE(lcData, at: cursor + 12))
                    codeSignature = CodeSignatureInfo(dataoff: dataoff, datasize: datasize)
                }

            case lcMain:
                if cmdsize >= 16 {
                    mainEntryOffset = readUInt64LE(lcData, at: cursor + 8)
                }

            case lcSegment64:
                if cmdsize >= 72 {
                    let segname = readFixedCString(lcData, at: cursor + 8, maxLen: 16)
                    let vmaddr = readUInt64LE(lcData, at: cursor + 24)
                    let vmsize = readUInt64LE(lcData, at: cursor + 32)
                    let fileoff = readUInt64LE(lcData, at: cursor + 40)
                    let filesize = readUInt64LE(lcData, at: cursor + 48)
                    let maxprot = readUInt32LE(lcData, at: cursor + 56)
                    let initprot = readUInt32LE(lcData, at: cursor + 60)
                    let nsects = readUInt32LE(lcData, at: cursor + 64)

                    var sections: [SectionInfo] = []
                    let safeSects = min(nsects, maxSectionsPerSegment)
                    var sectCursor = cursor + 72
                    for _ in 0..<safeSects {
                        guard sectCursor + 80 <= cursor + cmdsize else { break }
                        let sectname = readFixedCString(lcData, at: sectCursor, maxLen: 16)
                        let sSegname = readFixedCString(lcData, at: sectCursor + 16, maxLen: 16)
                        let addr = readUInt64LE(lcData, at: sectCursor + 32)
                        let size = readUInt64LE(lcData, at: sectCursor + 40)
                        let offset = readUInt32LE(lcData, at: sectCursor + 48)
                        sections.append(SectionInfo(
                            sectname: sectname,
                            segname: sSegname,
                            addr: addr,
                            size: size,
                            offset: offset
                        ))
                        sectCursor += 80
                    }

                    segments.append(SegmentInfo(
                        name: segname,
                        vmaddr: vmaddr,
                        vmsize: vmsize,
                        fileoff: fileoff,
                        filesize: filesize,
                        maxprot: maxprot,
                        initprot: initprot,
                        sections: sections
                    ))
                }

            case lcIdDylib:
                if let path = readLoadCommandString(lcData, cmdStart: cursor, cmdSize: cmdsize, strOffsetField: 8) {
                    dylibID = path
                }

            case lcLoadDylib, lcLoadWeakDylib, lcReexportDylib, lcLazyLoadDylib, lcLoadUpwardDylib:
                if let path = readLoadCommandString(lcData, cmdStart: cursor, cmdSize: cmdsize, strOffsetField: 8) {
                    let kind: String
                    switch cmd {
                    case lcLoadWeakDylib: kind = "weak"
                    case lcReexportDylib: kind = "reexport"
                    case lcLazyLoadDylib: kind = "lazy"
                    case lcLoadUpwardDylib: kind = "upward"
                    default: kind = "load"
                    }
                    dylibs.append(DylibInfo(kind: kind, path: path))
                }

            case lcRPath:
                if let path = readLoadCommandString(lcData, cmdStart: cursor, cmdSize: cmdsize, strOffsetField: 8) {
                    rpaths.append(path)
                }

            default:
                break
            }

            cursor += cmdsize
        }

        return ParsedMachO(
            fileSize: fileSize,
            isFat: isFat,
            fatSlices: fatSlices,
            sliceOffset: selectedSliceOffset,
            sliceSize: selectedSliceSize,
            cputype: cputype,
            cpusubtype: cpusubtype,
            architectureName: architectureName(cputype: cputype, cpusubtype: cpusubtype),
            filetype: filetype,
            fileTypeName: fileTypeName(filetype),
            ncmds: ncmds,
            sizeofcmds: sizeofcmds,
            flags: flags,
            uuid: uuidStr,
            encryptionInfo: encryptionInfo,
            codeSignature: codeSignature,
            mainEntryOffset: mainEntryOffset,
            segments: segments,
            dylibID: dylibID,
            dylibs: dylibs,
            rpaths: rpaths
        )
    }

    // MARK: - Atomic Binary Patch Transaction

    static func applyPatches(
        at binaryURL: URL,
        expectedUUID: String?,
        specs: [PatchSpec],
        dryRun: Bool,
        createBackup: Bool
    ) throws -> PatchTransactionResult {
        guard !specs.isEmpty else {
            throw LCBinaryPatchError.invalidArgument("No patches provided.")
        }

        // Phase 1: Complete read-only validation before touching a single byte on disk.
        let info = try parseMachO(at: binaryURL)

        if let enc = info.encryptionInfo, enc.cryptid != 0 {
            throw LCBinaryPatchError.encryptedBinary(cryptid: enc.cryptid)
        }

        if let expectedUUID, !expectedUUID.isEmpty {
            guard let actualUUID = info.uuid else {
                throw LCBinaryPatchError.uuidMismatch(expected: expectedUUID, actual: "None")
            }
            guard normalizeUUID(expectedUUID) == normalizeUUID(actualUUID) else {
                throw LCBinaryPatchError.uuidMismatch(expected: expectedUUID, actual: actualUUID)
            }
        }

        let reader = try LCBoundedFileReader(url: binaryURL)
        let sliceEnd = info.sliceOffset &+ info.sliceSize

        struct ValidatedPatch {
            let spec: PatchSpec
            let loc: TranslatedLocation
            let originalBytes: [UInt8]
            let resolvedPatchBytes: [UInt8]
        }

        var validated: [ValidatedPatch] = []
        validated.reserveCapacity(specs.count)
        var ranges: [(start: UInt64, end: UInt64, idx: Int)] = []

        for (idx, spec) in specs.enumerated() {
            let loc: TranslatedLocation
            switch spec.address {
            case .vmaddr(let vm):
                loc = try info.translateVMAddr(vm)
            case .fileOffset(let off):
                loc = try info.resolveInputFileOffset(off)
            }

            let resolvedBytes: [UInt8]
            if let asm = spec.asmSource, !asm.isEmpty {
                let startPC = loc.vmaddr ?? loc.sliceRelativeOffset
                let assembledData = try LCARM64Assembler.assembleToBytes(asm, startAddress: startPC)
                resolvedBytes = [UInt8](assembledData)
            } else {
                resolvedBytes = spec.patchBytes
            }

            guard !resolvedBytes.isEmpty else {
                throw LCBinaryPatchError.invalidArgument("Patch #\(idx + 1) has empty replacement bytes.")
            }

            let patchLen = UInt64(resolvedBytes.count)
            let (patchEnd, ov1) = loc.absoluteFileOffset.addingReportingOverflow(patchLen)
            guard !ov1, patchEnd <= sliceEnd else {
                throw LCBinaryPatchError.outOfBounds(
                    "Patch #\(idx + 1) (\(patchLen) B at \(String(format: "0x%llx", loc.absoluteFileOffset))) exceeds ARM64 slice bounds."
                )
            }

            // Reject overlapping patch byte ranges in the same transaction.
            for prev in ranges {
                if loc.absoluteFileOffset < prev.end && prev.start < patchEnd {
                    throw LCBinaryPatchError.invalidArgument(
                        "Patch #\(idx + 1) overlaps byte range with Patch #\(prev.idx + 1)."
                    )
                }
            }
            ranges.append((loc.absoluteFileOffset, patchEnd, idx))

            // Verify expected_hex if provided (can be >= patchBytes.count, e.g. checking 8-byte prologue before patching 4 bytes).
            let verifyLen = max(resolvedBytes.count, spec.expectedBytes?.count ?? 0)
            let (verifyEnd, ov2) = loc.absoluteFileOffset.addingReportingOverflow(UInt64(verifyLen))
            guard !ov2, verifyEnd <= sliceEnd else {
                throw LCBinaryPatchError.outOfBounds("Patch #\(idx + 1) expected_hex check exceeds ARM64 slice bounds.")
            }

            let diskData = try reader.readData(offset: loc.absoluteFileOffset, count: verifyLen)
            let diskBytes = [UInt8](diskData)

            if let expected = spec.expectedBytes {
                let actualPrefix = Array(diskBytes.prefix(expected.count))
                if actualPrefix != expected {
                    let labelStr = spec.label.map { " '\($0)'" } ?? ""
                    let vmStr = loc.vmaddr.map { " vmaddr=\(String(format: "0x%llx", $0))" } ?? ""
                    throw LCBinaryPatchError.verificationFailed(
                        "Patch #\(idx + 1)\(labelStr) at file_off=\(String(format: "0x%llx", loc.absoluteFileOffset))\(vmStr): expected '\(formatHex(expected))', found '\(formatHex(actualPrefix))'."
                    )
                }
            }

            let originalForPatch = Array(diskBytes.prefix(resolvedBytes.count))
            validated.append(ValidatedPatch(
                spec: spec,
                loc: loc,
                originalBytes: originalForPatch,
                resolvedPatchBytes: resolvedBytes
            ))
        }

        let beforeSHA = try computeStreamingSHA256(reader: reader)

        let entries = validated.map { v in
            AppliedPatchEntry(
                label: v.spec.label,
                vmaddr: v.loc.vmaddr,
                sliceRelativeOffset: v.loc.sliceRelativeOffset,
                absoluteFileOffset: v.loc.absoluteFileOffset,
                sectionName: v.loc.sectionName,
                originalBytes: v.originalBytes,
                patchedBytes: v.resolvedPatchBytes,
                asmSource: v.spec.asmSource
            )
        }

        if dryRun {
            return PatchTransactionResult(
                architectureName: info.architectureName,
                isFat: info.isFat,
                sliceOffset: info.sliceOffset,
                uuid: info.uuid,
                beforeSHA256: beforeSHA,
                afterSHA256: nil,
                backupURL: findExistingBackupURL(for: binaryURL),
                createdNewBackup: false,
                entries: entries
            )
        }

        // Phase 2: Create stock backup once (hidden dotfile so CodeSigner skips it) + atomic temp copy -> pwrite -> verify -> rename.
        let fm = FileManager.default
        var backupURL: URL? = nil
        var createdNewBackup = false

        if createBackup {
            if let existing = findExistingBackupURL(for: binaryURL) {
                backupURL = existing
                createdNewBackup = false
            } else {
                let newBackup = canonicalBackupURL(for: binaryURL)
                try fm.copyItem(at: binaryURL, to: newBackup)
                backupURL = newBackup
                createdNewBackup = true
            }
        }

        let originalPerms = (try? fm.attributesOfItem(atPath: binaryURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        let tempURL = binaryURL.deletingLastPathComponent()
            .appendingPathComponent(".\(binaryURL.lastPathComponent).lc_patch_tmp_\(UUID().uuidString)")
        try? fm.removeItem(at: tempURL)

        do {
            try fm.copyItem(at: binaryURL, to: tempURL)

            do {
                let fd = Darwin.open(tempURL.path, O_RDWR | O_CLOEXEC)
                guard fd >= 0 else {
                    let err = errno
                    throw LCBinaryPatchError.ioFailed("Failed to open temp binary for patching: \(String(cString: strerror(err))).")
                }
                defer { Darwin.close(fd) }

                for item in validated {
                    try writeAll(fd: fd, bytes: item.resolvedPatchBytes, offset: item.loc.absoluteFileOffset)
                }
                if Darwin.fsync(fd) != 0 {
                    let err = errno
                    throw LCBinaryPatchError.ioFailed("fsync failed on patched binary: \(String(cString: strerror(err))).")
                }
            }

            // Re-read & verify every patched byte BEFORE swapping onto the target path.
            let verifyReader = try LCBoundedFileReader(url: tempURL)
            for (idx, item) in validated.enumerated() {
                let writtenData = try verifyReader.readData(
                    offset: item.loc.absoluteFileOffset,
                    count: item.resolvedPatchBytes.count
                )
                if [UInt8](writtenData) != item.resolvedPatchBytes {
                    throw LCBinaryPatchError.verificationFailed("Post-write byte verification failed at patch #\(idx + 1).")
                }
            }

            let afterSHA = try computeStreamingSHA256(reader: verifyReader)
            try? fm.setAttributes([.posixPermissions: originalPerms], ofItemAtPath: tempURL.path)

            // Atomic replacement with new inode (discards kernel cached signature pages on iOS).
            guard Darwin.rename(tempURL.path, binaryURL.path) == 0 else {
                let err = errno
                throw LCBinaryPatchError.ioFailed("Atomic rename failed: \(String(cString: strerror(err))).")
            }

            return PatchTransactionResult(
                architectureName: info.architectureName,
                isFat: info.isFat,
                sliceOffset: info.sliceOffset,
                uuid: info.uuid,
                beforeSHA256: beforeSHA,
                afterSHA256: afterSHA,
                backupURL: backupURL,
                createdNewBackup: createdNewBackup,
                entries: entries
            )
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    static func canonicalBackupURL(for binaryURL: URL) -> URL {
        // Leading dot keeps the backup hidden from CodeSigner's NSDirectoryEnumerationSkipsHiddenFiles scan.
        binaryURL.deletingLastPathComponent()
            .appendingPathComponent(".\(binaryURL.lastPathComponent).lc_patch_backup")
    }

    static func findExistingBackupURL(for binaryURL: URL) -> URL? {
        let fm = FileManager.default
        let dir = binaryURL.deletingLastPathComponent()
        let candidates = [
            canonicalBackupURL(for: binaryURL),
            dir.appendingPathComponent("\(binaryURL.lastPathComponent).lc_patch_backup"),
            dir.appendingPathComponent(".lc_patch_backup")
        ]
        for candidate in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
                return candidate
            }
        }
        return nil
    }

    // MARK: - __TEXT Hex Pattern Search (Streaming / Bounded Memory)

    static func searchHexPatternInText(
        at url: URL,
        info: ParsedMachO,
        pattern: [UInt8],
        maxMatches: Int,
        chunkSize: Int
    ) throws -> PatternSearchResult {
        try searchHexPatternInText(
            at: url,
            info: info,
            pattern: pattern.map { Optional($0) },
            maxMatches: maxMatches,
            chunkSize: chunkSize
        )
    }

    static func searchHexPatternInText(
        at url: URL,
        info: ParsedMachO,
        pattern: [UInt8?],
        maxMatches: Int,
        chunkSize: Int
    ) throws -> PatternSearchResult {
        guard !pattern.isEmpty else {
            throw LCBinaryPatchError.invalidArgument("find_hex pattern must not be empty.")
        }
        guard pattern.count <= 256 else {
            throw LCBinaryPatchError.invalidArgument("find_hex pattern exceeds maximum length of 256 bytes.")
        }
        guard let anchorIndex = pattern.firstIndex(where: { $0 != nil }),
              let anchorByte = pattern[anchorIndex] else {
            throw LCBinaryPatchError.invalidArgument("find_hex pattern must contain at least one non-wildcard byte.")
        }
        guard let textSeg = info.segments.first(where: { $0.name == "__TEXT" }), textSeg.filesize > 0 else {
            throw LCBinaryPatchError.invalidMachO("Binary does not contain a readable __TEXT segment.")
        }

        let reader = try LCBoundedFileReader(url: url)
        let segStartAbs = info.sliceOffset &+ textSeg.fileoff
        let clampedSize = min(textSeg.filesize, info.sliceSize > textSeg.fileoff ? info.sliceSize - textSeg.fileoff : 0)
        let segEndAbs = segStartAbs &+ clampedSize
        guard segEndAbs <= reader.fileSize else {
            throw LCBinaryPatchError.outOfBounds("__TEXT segment exceeds file size.")
        }

        let effectiveChunk = max(chunkSize, pattern.count * 2)
        let overlap = pattern.count - 1
        let patLen = pattern.count

        var matches: [PatternMatch] = []
        var reachedCap = false
        var pos = segStartAbs

        while pos < segEndAbs && !reachedCap {
            let remaining = segEndAbs - pos
            let readLen = Int(min(UInt64(effectiveChunk), remaining))
            let chunkData = try reader.readData(offset: pos, count: readLen)
            let bytes = [UInt8](chunkData)

            if bytes.count >= patLen {
                let lastStart = bytes.count - patLen
                var i = 0
                while i <= lastStart {
                    if bytes[i + anchorIndex] == anchorByte {
                        var matched = true
                        var j = 0
                        while j < patLen {
                            if let expected = pattern[j], bytes[i + j] != expected {
                                matched = false
                                break
                            }
                            j += 1
                        }
                        if matched {
                            let matchAbs = pos &+ UInt64(i)
                            let matchSliceRel = matchAbs - info.sliceOffset
                            let matchVM = textSeg.vmaddr &+ (matchSliceRel - textSeg.fileoff)
                            let sectName = textSeg.sections.first { s in
                                let (sEnd, ov) = s.addr.addingReportingOverflow(s.size)
                                return !ov && matchVM >= s.addr && matchVM < sEnd
                            }?.sectname

                            let previewCount = min(16, bytes.count - i)
                            let previewBytes = Array(bytes[i..<(i + previewCount)])

                            matches.append(PatternMatch(
                                vmaddr: matchVM,
                                sliceRelativeOffset: matchSliceRel,
                                absoluteFileOffset: matchAbs,
                                sectionName: sectName,
                                previewBytes: previewBytes
                            ))
                            if matches.count >= maxMatches {
                                reachedCap = true
                                break
                            }
                        }
                    }
                    i += 1
                }
            }

            if pos &+ UInt64(readLen) >= segEndAbs {
                break
            }
            let step = UInt64(max(1, readLen - overlap))
            pos &+= step
        }

        return PatternSearchResult(matches: matches, reachedCap: reachedCap)
    }

    // MARK: - Hex & Preset Helpers

    static func resolvePresetBytes(_ preset: String) throws -> [UInt8] {
        switch preset.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ret":
            return [0xC0, 0x03, 0x5F, 0xD6] // ret
        case "nop", "b_plus_4":
            return [0x1F, 0x20, 0x03, 0xD5] // nop
        case "return_0", "return_false", "return_nil":
            return [0x00, 0x00, 0x80, 0xD2, 0xC0, 0x03, 0x5F, 0xD6] // mov x0, #0; ret
        case "return_1", "return_true":
            return [0x20, 0x00, 0x80, 0xD2, 0xC0, 0x03, 0x5F, 0xD6] // mov x0, #1; ret
        default:
            throw LCBinaryPatchError.invalidArgument(
                "Unknown preset '\(preset)'. Supported presets: ret, nop, return_0, return_false, return_nil, return_1, return_true, b_plus_4."
            )
        }
    }

    static func parseHexBytes(_ raw: String) throws -> [UInt8] {
        // Accept formats like "c0 03 5f d6", "c0035fd6", "0xc0, 0x03, 0x5f, 0xd6", "ff_c3_00_d1".
        let tokens = raw
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }

        var hexDigits = ""
        hexDigits.reserveCapacity(raw.count)
        for token in tokens {
            if token.hasPrefix("0x") || token.hasPrefix("0X") {
                hexDigits.append(contentsOf: token.dropFirst(2))
            } else {
                hexDigits.append(contentsOf: token)
            }
        }

        guard !hexDigits.isEmpty else {
            throw LCBinaryPatchError.invalidArgument("Hex byte string is empty.")
        }
        guard hexDigits.count % 2 == 0 else {
            throw LCBinaryPatchError.invalidArgument("Hex byte string '\(raw)' has an odd number of hex digits (\(hexDigits.count)).")
        }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(hexDigits.count / 2)
        let scalars = Array(hexDigits.unicodeScalars)
        var i = 0
        while i < scalars.count {
            guard let hi = hexNibble(scalars[i]), let lo = hexNibble(scalars[i + 1]) else {
                throw LCBinaryPatchError.invalidArgument("Invalid hex character in '\(raw)'.")
            }
            bytes.append((hi << 4) | lo)
            i += 2
        }
        return bytes
    }

    static func parseHexPattern(_ raw: String) throws -> [UInt8?] {
        // Accept formats like "fd 7b ?? a9", "fd7b??a9", "0xfd, 0x7b, ??, 0xa9", "fd_7b_??_a9".
        let tokens = raw
            .replacingOccurrences(of: ",", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }

        var stream = ""
        stream.reserveCapacity(raw.count)
        for token in tokens {
            if token == "?" {
                stream.append("??")
            } else if token.hasPrefix("0x") || token.hasPrefix("0X") {
                stream.append(contentsOf: token.dropFirst(2))
            } else {
                stream.append(contentsOf: token)
            }
        }

        guard !stream.isEmpty else {
            throw LCBinaryPatchError.invalidArgument("Hex pattern string is empty.")
        }
        guard stream.count % 2 == 0 else {
            throw LCBinaryPatchError.invalidArgument("Hex pattern '\(raw)' has an odd number of hex digits (\(stream.count)).")
        }

        var pattern: [UInt8?] = []
        pattern.reserveCapacity(stream.count / 2)
        let scalars = Array(stream.unicodeScalars)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "?" && scalars[i + 1] == "?" {
                pattern.append(nil)
            } else if let hi = hexNibble(scalars[i]), let lo = hexNibble(scalars[i + 1]) {
                pattern.append((hi << 4) | lo)
            } else {
                throw LCBinaryPatchError.invalidArgument("Invalid hex or wildcard token in '\(raw)' (use '??' for wildcard bytes).")
            }
            i += 2
        }
        return pattern
    }

    static func formatHexPattern(_ pattern: [UInt8?]) -> String {
        pattern.map { byte in
            byte.map { String(format: "%02x", $0) } ?? "??"
        }.joined(separator: " ")
    }

    static func formatHex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    static func normalizeUUID(_ uuid: String) -> String {
        uuid.uppercased()
            .replacingOccurrences(of: "-", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Lightweight ARM64 Instruction Disassembler

    static func summarizeARM64Bytes(_ bytes: [UInt8], baseVMAddr: UInt64?) -> String {
        guard bytes.count >= 4 else { return "(\(bytes.count) B)" }
        var parts: [String] = []
        var i = 0
        while i + 4 <= bytes.count {
            let word = UInt32(bytes[i])
                | (UInt32(bytes[i + 1]) << 8)
                | (UInt32(bytes[i + 2]) << 16)
                | (UInt32(bytes[i + 3]) << 24)
            let pc = (baseVMAddr ?? 0) &+ UInt64(i)
            parts.append(disassembleARM64Instruction(word, pc: pc))
            i += 4
        }
        return parts.joined(separator: "; ")
    }

    static func disassembleARM64Instruction(_ insn: UInt32, pc: UInt64) -> String {
        LCARM64Disassembler.disassembleInstruction(insn, pc: pc)
    }

    // MARK: - Low-Level Binary & Formatting Helpers

    private static func writeAll(fd: Int32, bytes: [UInt8], offset: UInt64) throws {
        var totalWritten = 0
        try bytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while totalWritten < bytes.count {
                let written = Darwin.pwrite(
                    fd,
                    base.advanced(by: totalWritten),
                    bytes.count - totalWritten,
                    off_t(offset) + off_t(totalWritten)
                )
                if written > 0 {
                    totalWritten += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    let err = errno
                    throw LCBinaryPatchError.ioFailed("pwrite failed at offset \(String(format: "0x%llx", offset)): \(String(cString: strerror(err))).")
                }
            }
        }
    }

    private static func computeStreamingSHA256(reader: LCBoundedFileReader) throws -> String {
        var hasher = SHA256()
        var offset: UInt64 = 0
        let chunkSize: UInt64 = 1024 * 1024
        while offset < reader.fileSize {
            let len = Int(min(chunkSize, reader.fileSize - offset))
            let data = try reader.readData(offset: offset, count: len)
            hasher.update(data: data)
            offset &+= UInt64(len)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func hexNibble(_ scalar: UnicodeScalar) -> UInt8? {
        switch scalar.value {
        case 48...57: return UInt8(scalar.value - 48)
        case 65...70: return UInt8(scalar.value - 55)
        case 97...102: return UInt8(scalar.value - 87)
        default: return nil
        }
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, at: offset))
        let hi = UInt64(readUInt32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return (UInt32(data[base]) << 24)
            | (UInt32(data[base + 1]) << 16)
            | (UInt32(data[base + 2]) << 8)
            | UInt32(data[base + 3])
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, at: offset))
        let lo = UInt64(readUInt32BE(data, at: offset + 4))
        return (hi << 32) | lo
    }

    private static func readFixedCString(_ data: Data, at offset: Int, maxLen: Int) -> String {
        let start = data.startIndex + offset
        let end = min(start + maxLen, data.endIndex)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(maxLen)
        var i = start
        while i < end {
            let b = data[i]
            if b == 0 { break }
            bytes.append(b)
            i += 1
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func readLoadCommandString(
        _ data: Data,
        cmdStart: Int,
        cmdSize: Int,
        strOffsetField: Int
    ) -> String? {
        guard strOffsetField + 4 <= cmdSize else { return nil }
        let strOffset = Int(readUInt32LE(data, at: cmdStart + strOffsetField))
        guard strOffset >= 8 && strOffset < cmdSize else { return nil }
        return readFixedCString(data, at: cmdStart + strOffset, maxLen: cmdSize - strOffset)
    }

    private static func architectureName(cputype: UInt32, cpusubtype: UInt32) -> String {
        let sub = cpusubtype & cpuSubtypeMask
        switch cputype {
        case cpuTypeARM64:
            return sub == 2 ? "arm64e" : "arm64"
        case cpuTypeARM64_32:
            return "arm64_32"
        case cpuTypeX86_64:
            return "x86_64"
        case cpuTypeARM:
            return "armv7"
        default:
            return String(format: "cpu(0x%x,sub=0x%x)", cputype, sub)
        }
    }

    private static func fileTypeName(_ filetype: UInt32) -> String {
        switch filetype {
        case 1: return "MH_OBJECT"
        case 2: return "MH_EXECUTE"
        case 6: return "MH_DYLIB"
        case 7: return "MH_DYLINKER"
        case 8: return "MH_BUNDLE"
        case 10: return "MH_DSYM"
        case 11: return "MH_KEXT_BUNDLE"
        default: return String(format: "filetype(%u)", filetype)
        }
    }
}
