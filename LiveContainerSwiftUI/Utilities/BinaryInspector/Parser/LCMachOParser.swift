//
//  LCMachOParser.swift
//  LiveContainerSwiftUI
//
//  Hardened, bounds-checked Mach-O binary parser, `LC_CODE_SIGNATURE` and
//  entitlements decoder, bundle target discovery, and LiveContainer
//  Compatibility Doctor. Operates exclusively via POSIX `pread(2)` reads.
//

import Foundation
import MachO

/// Internal parsed context shared across ObjC, Swift, Symbol, and String analyzers.
struct LCMachOParsedSliceContext: Sendable {
    let overview: LCMachOOverviewResult
    let vmMap: LCMachOVMMap
    let chainedFixups: LCMachOChainedFixupsDecoder
    let symtabOffset: UInt64?
    let symtabCount: UInt32
    let strtabOffset: UInt64?
    let strtabSize: UInt32
    let exportsTrieOffset: UInt64?
    let exportsTrieSize: UInt32
    let functionStartsOffset: UInt64?
    let functionStartsSize: UInt32

    init(
        overview: LCMachOOverviewResult,
        vmMap: LCMachOVMMap,
        chainedFixups: LCMachOChainedFixupsDecoder,
        symtabOffset: UInt64?,
        symtabCount: UInt32,
        strtabOffset: UInt64?,
        strtabSize: UInt32,
        exportsTrieOffset: UInt64?,
        exportsTrieSize: UInt32,
        functionStartsOffset: UInt64? = nil,
        functionStartsSize: UInt32 = 0
    ) {
        self.overview = overview
        self.vmMap = vmMap
        self.chainedFixups = chainedFixups
        self.symtabOffset = symtabOffset
        self.symtabCount = symtabCount
        self.strtabOffset = strtabOffset
        self.strtabSize = strtabSize
        self.exportsTrieOffset = exportsTrieOffset
        self.exportsTrieSize = exportsTrieSize
        self.functionStartsOffset = functionStartsOffset
        self.functionStartsSize = functionStartsSize
    }
}

/// Hardened nonisolated Mach-O binary parser and LiveContainer Compatibility Doctor.
enum LCMachOParser {
    static let maxLoadCommands: UInt32 = 8192
    static let maxSectionsPerSegment: UInt32 = 1024
    private static let maxFatSlices: UInt32 = 64

    // Custom LiveContainer marker for disabled ModuleLoader command
    static let lcDisabledModuleLoaderCmd: UInt32 = 0x114514

    // Code signature blob magics (big-endian)
    static let csMagicEmbeddedSignature: UInt32 = 0xfade0cc0
    static let csMagicCodeDirectory: UInt32 = 0xfade0c02
    static let csMagicEntitlements: UInt32 = 0xfade7171
    static let csMagicDEREntitlements: UInt32 = 0xfade7172
    static let csMagicBlobWrapper: UInt32 = 0xfade0b01

    static let csSlotCodeDirectory: UInt32 = 0
    static let csSlotEntitlements: UInt32 = 5
    static let csSlotDEREntitlements: UInt32 = 7
    static let csSlotSignature: UInt32 = 0x10000

    // MARK: - Bundle Target Discovery

    /// Lists all inspectable Mach-O binaries inside an app bundle (main executable,
    /// embedded `.framework`s, `.dylib`s, and `PlugIns/*.appex` executables),
    /// including `.disabled`-suffixed module payloads.
    static func listBundleTargets(
        bundleURL: URL,
        rootURL: URL? = nil,
        needsSecurityScope: Bool = false
    ) -> [LCMachOTargetItem] {
        let scopeRoot = rootURL ?? bundleURL
        let result = try? LCFileExplorerService.withSecurityScope(rootURL: scopeRoot, needsSecurityScope: needsSecurityScope) {
            var targets: [LCMachOTargetItem] = []
            var seenPaths = Set<String>()
            let rootPrefix = bundleURL.path.hasSuffix("/") ? bundleURL.path : bundleURL.path + "/"

            if let mainExec = LCBoundedFileReader.resolveMachOExecutableURL(for: bundleURL) {
                seenPaths.insert(mainExec.standardizedFileURL.path)
                targets.append(LCMachOTargetItem(
                    id: "main:\(mainExec.path)",
                    displayName: mainExec.lastPathComponent,
                    relativePath: mainExec.lastPathComponent,
                    executableURL: mainExec,
                    bundleURL: bundleURL,
                    kind: .appExecutable
                ))
            }

            let fm = FileManager.default
            if let enumerator = fm.enumerator(
                at: bundleURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) {
                for case let itemURL as URL in enumerator {
                    if Task.isCancelled { break }
                    let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey])
                    let isDir = values?.isDirectory ?? false
                    var baseName = itemURL.lastPathComponent
                    if baseName.hasSuffix(".disabled") {
                        baseName = String(baseName.dropLast(".disabled".count))
                    }
                    let ext = (baseName as NSString).pathExtension.lowercased()

                    if isDir && (ext == "framework" || ext == "appex") {
                        if let execURL = LCBoundedFileReader.resolveMachOExecutableURL(for: itemURL) {
                            let key = execURL.standardizedFileURL.path
                            if seenPaths.insert(key).inserted {
                                let rel = itemURL.path.hasPrefix(rootPrefix)
                                    ? String(itemURL.path.dropFirst(rootPrefix.count))
                                    : itemURL.lastPathComponent
                                targets.append(LCMachOTargetItem(
                                    id: "\(ext):\(rel)",
                                    displayName: itemURL.lastPathComponent,
                                    relativePath: rel,
                                    executableURL: execURL,
                                    bundleURL: itemURL,
                                    kind: ext == "framework" ? .framework : .plugin
                                ))
                            }
                        }
                        if ext == "framework" {
                            enumerator.skipDescendants()
                        }
                        continue
                    }

                    if !isDir && ext == "dylib" && LCBoundedFileReader.isMachOFile(at: itemURL) {
                        let key = itemURL.standardizedFileURL.path
                        if seenPaths.insert(key).inserted {
                            let rel = itemURL.path.hasPrefix(rootPrefix)
                                ? String(itemURL.path.dropFirst(rootPrefix.count))
                                : itemURL.lastPathComponent
                            targets.append(LCMachOTargetItem(
                                id: "dylib:\(rel)",
                                displayName: itemURL.lastPathComponent,
                                relativePath: rel,
                                executableURL: itemURL,
                                bundleURL: bundleURL,
                                kind: .dylib
                            ))
                        }
                    }
                }
            }

            return targets
        }
        return result ?? []
    }

    // MARK: - Top-Level Entry Point

    /// Parses a Mach-O binary overview, segments, load commands, dependencies,
    /// code signature, entitlements, and LiveContainer compatibility checks.
    static func parseSliceContext(
        at url: URL,
        sliceIndex: Int? = nil,
        bundleRootURL: URL? = nil,
        rootURL: URL? = nil,
        needsSecurityScope: Bool = false
    ) throws -> LCMachOParsedSliceContext {
        let scopeRoot = rootURL ?? url
        return try LCFileExplorerService.withSecurityScope(rootURL: scopeRoot, needsSecurityScope: needsSecurityScope) {
            let reader = try LCBoundedFileReader(url: url)
            let slices = try enumerateSlices(reader: reader)
            guard !slices.isEmpty else {
                throw LCMachOInspectorError.notMachOFile
            }

            let chosenSlice: LCMachOArchitectureSlice
            if let sliceIndex {
                guard sliceIndex >= 0 && sliceIndex < slices.count else {
                    throw LCMachOInspectorError.invalidSliceIndex(sliceIndex)
                }
                chosenSlice = slices[sliceIndex]
            } else {
                // Prefer arm64, then arm64e, then any 64-bit slice, else first slice
                chosenSlice = slices.first(where: { $0.architectureName == "arm64" })
                    ?? slices.first(where: { $0.architectureName == "arm64e" })
                    ?? slices.first(where: { $0.is64Bit })
                    ?? slices[0]
            }

            return try parseSingleSlice(
                reader: reader,
                allSlices: slices,
                slice: chosenSlice,
                bundleRootURL: bundleRootURL,
                needsSecurityScope: needsSecurityScope
            )
        }
    }

    // MARK: - Fat & Thin Slice Enumeration

    static func enumerateSlices(reader: LCBoundedFileReader) throws -> [LCMachOArchitectureSlice] {
        guard reader.fileSize >= 4 else {
            throw LCMachOInspectorError.truncatedHeader(expected: 4, available: reader.fileSize)
        }
        let magicLE = try reader.readUInt32(offset: 0, bigEndian: false)

        switch magicLE {
        case 0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe:
            let is64 = (magicLE == 0xfeedfacf || magicLE == 0xcffaedfe)
            let swapped = (magicLE == 0xcefaedfe || magicLE == 0xcffaedfe)
            let headerSize: UInt64 = is64 ? 32 : 28
            guard reader.fileSize >= headerSize else {
                throw LCMachOInspectorError.truncatedHeader(expected: Int(headerSize), available: reader.fileSize)
            }
            let cpuType = try reader.readUInt32(offset: 4, bigEndian: swapped)
            let cpuSubtype = try reader.readUInt32(offset: 8, bigEndian: swapped)
            return [LCMachOArchitectureSlice(
                index: 0,
                cpuType: cpuType,
                cpuSubtype: cpuSubtype,
                architectureName: architectureName(cpuType: cpuType, cpuSubtype: cpuSubtype),
                fileOffset: 0,
                size: reader.fileSize,
                is64Bit: is64,
                isByteSwapped: swapped
            )]

        case 0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca:
            let isFat64 = (magicLE == 0xcafebabf || magicLE == 0xbfbafeca)
            let fatBigEndian = (magicLE == 0xbebafeca || magicLE == 0xbfbafeca)
            guard reader.fileSize >= 8 else {
                throw LCMachOInspectorError.truncatedHeader(expected: 8, available: reader.fileSize)
            }
            let archCount = try reader.readUInt32(offset: 4, bigEndian: fatBigEndian)
            guard archCount >= 1 && archCount <= maxFatSlices else {
                throw LCMachOInspectorError.notMachOFile
            }
            let entrySize: UInt64 = isFat64 ? 32 : 20
            let tableEnd = 8 + UInt64(archCount) * entrySize
            guard tableEnd <= reader.fileSize else {
                throw LCMachOInspectorError.truncatedHeader(expected: Int(min(tableEnd, UInt64(Int.max))), available: reader.fileSize)
            }

            var slices: [LCMachOArchitectureSlice] = []
            for idx in 0..<Int(archCount) {
                let base = 8 + UInt64(idx) * entrySize
                let cpuType = try reader.readUInt32(offset: base, bigEndian: fatBigEndian)
                let cpuSubtype = try reader.readUInt32(offset: base + 4, bigEndian: fatBigEndian)
                let sliceOffset: UInt64
                let sliceSize: UInt64
                if isFat64 {
                    sliceOffset = try reader.readUInt64(offset: base + 8, bigEndian: fatBigEndian)
                    sliceSize = try reader.readUInt64(offset: base + 16, bigEndian: fatBigEndian)
                } else {
                    sliceOffset = UInt64(try reader.readUInt32(offset: base + 8, bigEndian: fatBigEndian))
                    sliceSize = UInt64(try reader.readUInt32(offset: base + 12, bigEndian: fatBigEndian))
                }
                let (sliceEnd, ov) = sliceOffset.addingReportingOverflow(sliceSize)
                guard !ov, sliceSize >= 28, sliceEnd <= reader.fileSize else { continue }
                let sliceMagic = try reader.readUInt32(offset: sliceOffset, bigEndian: false)
                guard sliceMagic == 0xfeedface || sliceMagic == 0xcefaedfe
                        || sliceMagic == 0xfeedfacf || sliceMagic == 0xcffaedfe else {
                    continue
                }
                let is64 = (sliceMagic == 0xfeedfacf || sliceMagic == 0xcffaedfe)
                let isSwapped = (sliceMagic == 0xcefaedfe || sliceMagic == 0xcffaedfe)
                slices.append(LCMachOArchitectureSlice(
                    index: slices.count,
                    cpuType: cpuType,
                    cpuSubtype: cpuSubtype,
                    architectureName: architectureName(cpuType: cpuType, cpuSubtype: cpuSubtype),
                    fileOffset: sliceOffset,
                    size: sliceSize,
                    is64Bit: is64,
                    isByteSwapped: isSwapped
                ))
            }
            return slices

        default:
            throw LCMachOInspectorError.notMachOFile
        }
    }

    // MARK: - Formatting & Lookup Helpers

    static func readU32(_ data: Data, at offset: Int, bigEndian: Bool) -> UInt32 {
        let raw = data.lcReadUInt32(at: offset) ?? 0
        return bigEndian ? raw.bigEndian : UInt32(littleEndian: raw)
    }

    static func readU64(_ data: Data, at offset: Int, bigEndian: Bool) -> UInt64 {
        let raw = data.lcReadUInt64(at: offset) ?? 0
        return bigEndian ? raw.bigEndian : UInt64(littleEndian: raw)
    }

    static func readFixedString(_ data: Data, at offset: Int, maxLen: Int) -> String {
        guard offset >= 0, offset < data.count, maxLen > 0 else { return "" }
        let safeLen = min(maxLen, data.count - offset)
        let start = data.startIndex + offset
        let slice = data[start..<(start + safeLen)]
        if let zero = slice.firstIndex(of: 0) {
            return String(decoding: slice[..<zero], as: UTF8.self)
        }
        return String(decoding: slice, as: UTF8.self)
    }

    static func formatPackedVersion(_ raw: UInt32) -> String {
        let major = (raw >> 16) & 0xFFFF
        let minor = (raw >> 8) & 0xFF
        let patch = raw & 0xFF
        return patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)"
    }

    static func formatProtection(_ prot: UInt32) -> String {
        let r = (prot & 1) != 0 ? "r" : "-"
        let w = (prot & 2) != 0 ? "w" : "-"
        let x = (prot & 4) != 0 ? "x" : "-"
        return "\(r)\(w)\(x)"
    }

    static func summarizeEntitlementValue(_ value: Any?) -> String {
        if let num = value as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return num.boolValue ? "true" : "false"
        }
        switch value {
        case let b as Bool:
            return b ? "true" : "false"
        case let s as String:
            return s
        case let d as Data:
            return "\(d.count) bytes"
        case let arr as [Any]:
            return arr.map { String(describing: $0) }.joined(separator: ", ")
        case let dict as [String: Any]:
            return "\(dict.count) keys"
        case let v?:
            return String(describing: v)
        case nil:
            return ""
        }
    }

    static func architectureName(cpuType: UInt32, cpuSubtype: UInt32) -> String {
        let maskedSub = cpuSubtype & 0x00FF_FFFF
        switch Int32(bitPattern: cpuType) {
        case CPU_TYPE_ARM64:
            if maskedSub == UInt32(CPU_SUBTYPE_ARM64E) { return "arm64e" }
            return "arm64"
        case CPU_TYPE_ARM64_32:
            return "arm64_32"
        case CPU_TYPE_ARM:
            switch Int32(maskedSub) {
            case CPU_SUBTYPE_ARM_V7S: return "armv7s"
            case CPU_SUBTYPE_ARM_V7K: return "armv7k"
            case CPU_SUBTYPE_ARM_V7: return "armv7"
            default: return "arm(\(maskedSub))"
            }
        case CPU_TYPE_X86_64:
            return "x86_64"
        case CPU_TYPE_X86:
            return "i386"
        default:
            return String(format: "cpu_0x%X", cpuType)
        }
    }

    static func fileTypeName(_ fileType: UInt32) -> String {
        switch Int32(bitPattern: fileType) {
        case MH_OBJECT: return "MH_OBJECT (Relocatable)"
        case MH_EXECUTE: return "MH_EXECUTE (Executable)"
        case MH_DYLIB: return "MH_DYLIB (Dynamic Library)"
        case MH_DYLINKER: return "MH_DYLINKER"
        case MH_BUNDLE: return "MH_BUNDLE (Loadable Bundle)"
        case MH_DSYM: return "MH_DSYM (Debug Symbols)"
        case MH_KEXT_BUNDLE: return "MH_KEXT_BUNDLE"
        default: return "Type \(fileType)"
        }
    }

    static func headerFlagNames(_ flags: UInt32) -> [String] {
        let mapping: [(UInt32, String)] = [
            (UInt32(MH_NOUNDEFS), "NOUNDEFS"),
            (UInt32(MH_DYLDLINK), "DYLDLINK"),
            (UInt32(MH_TWOLEVEL), "TWOLEVEL"),
            (UInt32(MH_PIE), "PIE"),
            (UInt32(MH_NO_HEAP_EXECUTION), "NO_HEAP_EXEC"),
            (UInt32(MH_APP_EXTENSION_SAFE), "APP_EXT_SAFE"),
            (UInt32(MH_HAS_TLV_DESCRIPTORS), "TLV"),
            (UInt32(MH_WEAK_DEFINES), "WEAK_DEFINES"),
            (UInt32(MH_BINDS_TO_WEAK), "BINDS_TO_WEAK"),
            (UInt32(MH_ALLOW_STACK_EXECUTION), "ALLOW_STACK_EXEC"),
        ]
        return mapping.compactMap { (flags & $0.0) != 0 ? $0.1 : nil }
    }

    static func dylibKind(for cmd: UInt32) -> LCMachODylibKind {
        switch cmd {
        case UInt32(LC_ID_DYLIB): return .id
        case UInt32(LC_LOAD_WEAK_DYLIB): return .weak
        case UInt32(LC_REEXPORT_DYLIB): return .reexport
        case UInt32(LC_LOAD_UPWARD_DYLIB): return .upward
        case UInt32(LC_LAZY_LOAD_DYLIB): return .lazy
        default: return .required
        }
    }

    static func platformDisplayName(_ platform: UInt32) -> String {
        switch platform {
        case 1: return "macOS"
        case 2: return "iOS"
        case 3: return "tvOS"
        case 4: return "watchOS"
        case 5: return "bridgeOS"
        case 6: return "Mac Catalyst"
        case 7: return "iOS Simulator"
        case 8: return "tvOS Simulator"
        case 9: return "watchOS Simulator"
        case 11: return "visionOS"
        case 12: return "visionOS Simulator"
        default: return "Platform \(platform)"
        }
    }

    static func legacyPlatformName(for cmd: UInt32) -> String {
        switch cmd {
        case UInt32(LC_VERSION_MIN_IPHONEOS): return "iOS"
        case UInt32(LC_VERSION_MIN_MACOSX): return "macOS"
        case UInt32(LC_VERSION_MIN_TVOS): return "tvOS"
        case UInt32(LC_VERSION_MIN_WATCHOS): return "watchOS"
        default: return "Unknown"
        }
    }

    static func codeSignHashName(_ hashType: UInt8) -> String {
        switch hashType {
        case 1: return "SHA-1"
        case 2: return "SHA-256"
        case 3: return "SHA-256 (Truncated)"
        case 4: return "SHA-384"
        default: return "Type \(hashType)"
        }
    }

    static func codeSignFlagNames(_ flags: UInt32) -> [String] {
        let mapping: [(UInt32, String)] = [
            (0x0000_0002, "ADHOC"),
            (0x0000_0200, "KILL"),
            (0x0000_0800, "RESTRICT"),
            (0x0000_1000, "ENFORCEMENT"),
            (0x0000_2000, "LIBRARY_VALIDATION"),
            (0x0001_0000, "RUNTIME"),
            (0x0002_0000, "LINKER_SIGNED"),
        ]
        return mapping.compactMap { (flags & $0.0) != 0 ? $0.1 : nil }
    }

    static func loadCommandName(_ cmd: UInt32) -> String {
        switch cmd {
        case UInt32(LC_SEGMENT): return "LC_SEGMENT"
        case UInt32(LC_SEGMENT_64): return "LC_SEGMENT_64"
        case UInt32(LC_SYMTAB): return "LC_SYMTAB"
        case UInt32(LC_DYSYMTAB): return "LC_DYSYMTAB"
        case UInt32(LC_LOAD_DYLIB): return "LC_LOAD_DYLIB"
        case UInt32(LC_ID_DYLIB): return "LC_ID_DYLIB"
        case UInt32(LC_LOAD_DYLINKER): return "LC_LOAD_DYLINKER"
        case UInt32(LC_LOAD_WEAK_DYLIB): return "LC_LOAD_WEAK_DYLIB"
        case UInt32(LC_REEXPORT_DYLIB): return "LC_REEXPORT_DYLIB"
        case UInt32(LC_LOAD_UPWARD_DYLIB): return "LC_LOAD_UPWARD_DYLIB"
        case UInt32(LC_LAZY_LOAD_DYLIB): return "LC_LAZY_LOAD_DYLIB"
        case UInt32(LC_UUID): return "LC_UUID"
        case UInt32(LC_RPATH): return "LC_RPATH"
        case UInt32(LC_CODE_SIGNATURE): return "LC_CODE_SIGNATURE"
        case UInt32(LC_SEGMENT_SPLIT_INFO): return "LC_SEGMENT_SPLIT_INFO"
        case UInt32(LC_ENCRYPTION_INFO): return "LC_ENCRYPTION_INFO"
        case UInt32(LC_ENCRYPTION_INFO_64): return "LC_ENCRYPTION_INFO_64"
        case UInt32(LC_DYLD_INFO): return "LC_DYLD_INFO"
        case UInt32(LC_DYLD_INFO_ONLY): return "LC_DYLD_INFO_ONLY"
        case UInt32(LC_VERSION_MIN_MACOSX): return "LC_VERSION_MIN_MACOSX"
        case UInt32(LC_VERSION_MIN_IPHONEOS): return "LC_VERSION_MIN_IPHONEOS"
        case UInt32(LC_VERSION_MIN_TVOS): return "LC_VERSION_MIN_TVOS"
        case UInt32(LC_VERSION_MIN_WATCHOS): return "LC_VERSION_MIN_WATCHOS"
        case UInt32(LC_FUNCTION_STARTS): return "LC_FUNCTION_STARTS"
        case UInt32(LC_MAIN): return "LC_MAIN"
        case UInt32(LC_DATA_IN_CODE): return "LC_DATA_IN_CODE"
        case UInt32(LC_SOURCE_VERSION): return "LC_SOURCE_VERSION"
        case UInt32(LC_BUILD_VERSION): return "LC_BUILD_VERSION"
        case UInt32(LC_DYLD_EXPORTS_TRIE): return "LC_DYLD_EXPORTS_TRIE"
        case UInt32(LC_DYLD_CHAINED_FIXUPS): return "LC_DYLD_CHAINED_FIXUPS"
        case lcDisabledModuleLoaderCmd: return "LC_DISABLED_MODULELOADER"
        default: return String(format: "LC_0x%X", cmd)
        }
    }
}