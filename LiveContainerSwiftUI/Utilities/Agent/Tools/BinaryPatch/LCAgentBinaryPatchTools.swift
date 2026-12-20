//
//  LCAgentBinaryPatchTools.swift
//  LiveContainerSwiftUI
//
//  Native Mach-O 64-bit / FAT inspection, ARM64 instruction summary, atomic
//  hex/preset binary patching with backup & re-signing, composable on-device
//  IPA repacking/module-injection/signing, and PatchedIPAs management tools.
//

import CryptoKit
import Foundation

enum LCAgentBinaryPatchTools {
    private static let maxOutputChars = 28_000
    static let maxInspectBytes = 4096
    static let defaultInspectBytes = 64
    static let maxPatternMatches = 25
    static let searchChunkSize = 4 * 1024 * 1024
    private static let sha256ChunkSize = 1024 * 1024
    static let patchedIPAsFolderName = "PatchedIPAs"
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

    // MARK: - Argument Parsers

    static func isPresentArgument(_ value: LCJSONValue?) -> Bool {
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

    static func parsePatchSpecs(from rawArray: [LCJSONValue]) throws -> [LCMachOBinaryEngine.PatchSpec] {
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

    static func parseScopedBinaryPatchRequests(_ rawArray: [LCJSONValue]?) throws -> [ScopedBinaryPatchRequest] {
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

    static func parseModuleInjectionRequests(_ rawArray: [LCJSONValue]?) throws -> [ModuleInjectionRequest] {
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

    static func parseMachOEditRequests(_ rawArray: [LCJSONValue]?) throws -> [MachOEditRequest] {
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

    static func matchComponents(query: String, in components: [LCPackageComponentItem]) -> [LCPackageComponentItem] {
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

    // MARK: - General Formatting, Streaming SHA-256 & Progress Helpers

    static func emitProgress(
        _ handler: (@MainActor @Sendable (String, String) -> Void)?,
        stage: String,
        detail: String
    ) async {
        guard let handler else { return }
        await MainActor.run {
            handler(stage, detail)
        }
    }

    static func lcRunOffMainNoThrow<T: Sendable>(
        _ operation: @escaping @Sendable () -> T
    ) async -> T {
        await Task.detached(priority: .userInitiated) {
            operation()
        }.value
    }

    static func computeStreamingSHA256(of url: URL) throws -> String {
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

    static func formatByteInspection(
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

    static func formatProt(_ prot: UInt32) -> String {
        let r = (prot & 1) != 0 ? "r" : "-"
        let w = (prot & 2) != 0 ? "w" : "-"
        let x = (prot & 4) != 0 ? "x" : "-"
        return r + w + x
    }

    static func hex64(_ value: UInt64) -> String {
        String(format: "0x%llx", value)
    }

    static func hex32(_ value: UInt32) -> String {
        String(format: "0x%x", value)
    }

    static func readLE32(_ bytes: [UInt8], at index: Int) -> UInt32 {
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

    static func truncateOutput(_ text: String, limit: Int = maxOutputChars) -> String {
        guard text.count > limit else { return text }
        let kept = String(text.prefix(limit))
        return "\(kept)\n… [truncated \(text.count - limit) chars]"
    }
}
