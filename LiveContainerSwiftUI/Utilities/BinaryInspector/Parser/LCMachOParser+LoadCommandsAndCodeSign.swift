//
//  LCMachOParser+LoadCommandsAndCodeSign.swift
//  LiveContainerSwiftUI
//
//  Single-slice Mach-O load-command walker, segment/section parsers, and
//  `LC_CODE_SIGNATURE` / entitlements parser.
//

import CryptoKit
import Foundation
import MachO

extension LCMachOParser {
    // MARK: - Single Slice Parsing

    static func parseSingleSlice(
        reader: LCBoundedFileReader,
        allSlices: [LCMachOArchitectureSlice],
        slice: LCMachOArchitectureSlice,
        bundleRootURL: URL?,
        needsSecurityScope: Bool
    ) throws -> LCMachOParsedSliceContext {
        let headerSize: UInt64 = slice.is64Bit ? 32 : 28
        guard slice.size >= headerSize else {
            throw LCMachOInspectorError.truncatedHeader(expected: Int(headerSize), available: slice.size)
        }

        let swapped = slice.isByteSwapped
        let base = slice.fileOffset
        let magic = try reader.readUInt32(offset: base, bigEndian: false)
        let cpuType = try reader.readUInt32(offset: base + 4, bigEndian: swapped)
        let cpuSubtype = try reader.readUInt32(offset: base + 8, bigEndian: swapped)
        let fileType = try reader.readUInt32(offset: base + 12, bigEndian: swapped)
        let ncmds = try reader.readUInt32(offset: base + 16, bigEndian: swapped)
        let sizeofcmds = try reader.readUInt32(offset: base + 20, bigEndian: swapped)
        let flags = try reader.readUInt32(offset: base + 24, bigEndian: swapped)

        var diagnostics: [String] = []
        let loadCmdsStart = headerSize
        let availableForCmds = slice.size - loadCmdsStart
        let effectiveCmdBytes = min(UInt64(sizeofcmds), availableForCmds)
        if UInt64(sizeofcmds) > availableForCmds {
            diagnostics.append("Header sizeofcmds (\(sizeofcmds)) exceeds slice size; clamped safely to \(availableForCmds) bytes.")
        }
        if ncmds > maxLoadCommands {
            diagnostics.append("Binary declares \(ncmds) load commands; capped safely to \(maxLoadCommands).")
        }

        let cmdData = try reader.readData(
            offset: base + loadCmdsStart,
            count: Int(min(effectiveCmdBytes, UInt64(LCBoundedFileReader.maxSingleReadBytes)))
        )

        var segments: [LCMachOSegmentInfo] = []
        var loadCommands: [LCMachOLoadCommandInfo] = []
        var dylibs: [LCMachODylibDependency] = []
        var rpaths: [String] = []

        var uuidString: String?
        var platformName: String?
        var minOSVersion: String?
        var sdkVersion: String?
        var sourceVersion: String?
        var entryPointOffset: UInt64?
        var cryptID: UInt32 = 0
        var hasChainedFixups = false
        var hasExportsTrie = false
        var hasCodeSignature = false
        var hasDisabledModuleLoaderMarker = false

        var codeSigDataOffset: UInt64?
        var codeSigDataSize: UInt64?
        var chainedFixupsOffset: UInt64?
        var chainedFixupsSize: UInt64?
        var symtabOffset: UInt64?
        var symtabCount: UInt32 = 0
        var strtabOffset: UInt64?
        var strtabSize: UInt32 = 0
        var exportsTrieOffset: UInt64?
        var exportsTrieSize: UInt32 = 0
        var functionStartsOffset: UInt64?
        var functionStartsSize: UInt32 = 0

        var cursor = 0
        let maxCount = Int(min(ncmds, maxLoadCommands))

        for cmdIndex in 0..<maxCount {
            if Task.isCancelled { break }
            guard cursor + 8 <= cmdData.count else {
                diagnostics.append("Load command stream ended early at command #\(cmdIndex).")
                break
            }
            let rawCmd = readU32(cmdData, at: cursor, bigEndian: swapped)
            let rawCmdSize = readU32(cmdData, at: cursor + 4, bigEndian: swapped)

            guard rawCmdSize >= 8, rawCmdSize % 4 == 0 else {
                diagnostics.append("Stopped load command walk at #\(cmdIndex): invalid cmdsize \(rawCmdSize).")
                break
            }
            let cmdSizeInt = Int(rawCmdSize)
            guard cursor + cmdSizeInt <= cmdData.count else {
                diagnostics.append("Stopped load command walk at #\(cmdIndex): command exceeds sizeofcmds.")
                break
            }

            let cmdSlice = Data(cmdData[cursor..<(cursor + cmdSizeInt)])
            let cmdFileOffset = base + loadCmdsStart + UInt64(cursor)
            var summary = ""

            switch rawCmd {
            case UInt32(LC_SEGMENT_64):
                if let seg = parseSegment64(cmdSlice, bigEndian: swapped) {
                    segments.append(seg)
                    summary = "\(seg.name) (\(seg.protectionString), \(seg.sections.count) sections)"
                }

            case UInt32(LC_SEGMENT):
                if let seg = parseSegment32(cmdSlice, bigEndian: swapped) {
                    segments.append(seg)
                    summary = "\(seg.name) (\(seg.protectionString), \(seg.sections.count) sections)"
                }

            case UInt32(LC_LOAD_DYLIB), UInt32(LC_LOAD_WEAK_DYLIB), UInt32(LC_REEXPORT_DYLIB),
                 UInt32(LC_LOAD_UPWARD_DYLIB), UInt32(LC_LAZY_LOAD_DYLIB), UInt32(LC_ID_DYLIB):
                if cmdSlice.count >= 24 {
                    let strOffset = Int(readU32(cmdSlice, at: 8, bigEndian: swapped))
                    let curVer = formatPackedVersion(readU32(cmdSlice, at: 16, bigEndian: swapped))
                    let compatVer = formatPackedVersion(readU32(cmdSlice, at: 20, bigEndian: swapped))
                    let path = strOffset < cmdSlice.count ? cmdSlice.lcReadCString(at: strOffset, maxLength: cmdSlice.count - strOffset) : ""
                    let kind = dylibKind(for: rawCmd)
                    dylibs.append(LCMachODylibDependency(
                        index: dylibs.count,
                        path: path,
                        kind: kind,
                        currentVersion: curVer,
                        compatibilityVersion: compatVer,
                        statusNote: nil,
                        isPotentiallyBroken: false
                    ))
                    summary = path
                }

            case UInt32(LC_RPATH):
                if cmdSlice.count >= 12 {
                    let strOffset = Int(readU32(cmdSlice, at: 8, bigEndian: swapped))
                    if strOffset < cmdSlice.count {
                        let path = cmdSlice.lcReadCString(at: strOffset, maxLength: cmdSlice.count - strOffset)
                        rpaths.append(path)
                        summary = path
                    }
                }

            case UInt32(LC_UUID):
                if cmdSlice.count >= 24 {
                    let bytes = Array(cmdSlice[8..<24])
                    let uuid = UUID(uuid: (
                        bytes[0], bytes[1], bytes[2], bytes[3],
                        bytes[4], bytes[5], bytes[6], bytes[7],
                        bytes[8], bytes[9], bytes[10], bytes[11],
                        bytes[12], bytes[13], bytes[14], bytes[15]
                    ))
                    uuidString = uuid.uuidString
                    summary = uuid.uuidString
                }

            case UInt32(LC_BUILD_VERSION):
                if cmdSlice.count >= 24 {
                    let platform = readU32(cmdSlice, at: 8, bigEndian: swapped)
                    let minos = readU32(cmdSlice, at: 12, bigEndian: swapped)
                    let sdk = readU32(cmdSlice, at: 16, bigEndian: swapped)
                    platformName = platformDisplayName(platform)
                    minOSVersion = formatPackedVersion(minos)
                    sdkVersion = formatPackedVersion(sdk)
                    summary = "\(platformName ?? "Platform \(platform)") minOS \(minOSVersion ?? "?") SDK \(sdkVersion ?? "?")"
                }

            case UInt32(LC_VERSION_MIN_IPHONEOS), UInt32(LC_VERSION_MIN_MACOSX),
                 UInt32(LC_VERSION_MIN_TVOS), UInt32(LC_VERSION_MIN_WATCHOS):
                if cmdSlice.count >= 16 {
                    let minVer = formatPackedVersion(readU32(cmdSlice, at: 8, bigEndian: swapped))
                    let sdkVer = formatPackedVersion(readU32(cmdSlice, at: 12, bigEndian: swapped))
                    if platformName == nil {
                        platformName = legacyPlatformName(for: rawCmd)
                    }
                    if minOSVersion == nil { minOSVersion = minVer }
                    if sdkVersion == nil { sdkVersion = sdkVer }
                    summary = "minOS \(minVer), SDK \(sdkVer)"
                }

            case UInt32(LC_SOURCE_VERSION):
                if cmdSlice.count >= 16 {
                    let raw = readU64(cmdSlice, at: 8, bigEndian: swapped)
                    let a = (raw >> 40) & 0xFFFFFF
                    let b = (raw >> 30) & 0x3FF
                    let c = (raw >> 20) & 0x3FF
                    let d = (raw >> 10) & 0x3FF
                    let e = raw & 0x3FF
                    let formatted = "\(a).\(b).\(c).\(d).\(e)"
                    sourceVersion = formatted
                    summary = formatted
                }

            case UInt32(LC_MAIN):
                if cmdSlice.count >= 16 {
                    let entryOff = readU64(cmdSlice, at: 8, bigEndian: swapped)
                    entryPointOffset = entryOff
                    summary = String(format: "entryoff 0x%llX", entryOff)
                }

            case UInt32(LC_ENCRYPTION_INFO), UInt32(LC_ENCRYPTION_INFO_64):
                if cmdSlice.count >= 20 {
                    let cid = readU32(cmdSlice, at: 16, bigEndian: swapped)
                    cryptID = cid
                    summary = cid == 0 ? "Decrypted (cryptid = 0)" : "Encrypted (cryptid = \(cid))"
                }

            case UInt32(LC_CODE_SIGNATURE):
                if cmdSlice.count >= 16 {
                    let off = UInt64(readU32(cmdSlice, at: 8, bigEndian: swapped))
                    let sz = UInt64(readU32(cmdSlice, at: 12, bigEndian: swapped))
                    hasCodeSignature = sz > 0
                    codeSigDataOffset = off
                    codeSigDataSize = sz
                    summary = String(format: "offset 0x%llX, %llu B", off, sz)
                }

            case UInt32(LC_DYLD_CHAINED_FIXUPS):
                if cmdSlice.count >= 16 {
                    let off = UInt64(readU32(cmdSlice, at: 8, bigEndian: swapped))
                    let sz = UInt64(readU32(cmdSlice, at: 12, bigEndian: swapped))
                    hasChainedFixups = sz > 0
                    chainedFixupsOffset = off
                    chainedFixupsSize = sz
                    summary = String(format: "offset 0x%llX, %llu B", off, sz)
                }

            case UInt32(LC_DYLD_EXPORTS_TRIE):
                if cmdSlice.count >= 16 {
                    let off = UInt64(readU32(cmdSlice, at: 8, bigEndian: swapped))
                    let sz = readU32(cmdSlice, at: 12, bigEndian: swapped)
                    hasExportsTrie = sz > 0
                    exportsTrieOffset = off
                    exportsTrieSize = sz
                    summary = String(format: "offset 0x%llX, %u B", off, sz)
                }

            case UInt32(LC_FUNCTION_STARTS):
                if cmdSlice.count >= 16 {
                    let off = UInt64(readU32(cmdSlice, at: 8, bigEndian: swapped))
                    let sz = readU32(cmdSlice, at: 12, bigEndian: swapped)
                    functionStartsOffset = off
                    functionStartsSize = sz
                    summary = String(format: "offset 0x%llX, %u B", off, sz)
                }

            case UInt32(LC_DYLD_INFO), UInt32(LC_DYLD_INFO_ONLY):
                if cmdSlice.count >= 48 {
                    let expOff = UInt64(readU32(cmdSlice, at: 40, bigEndian: swapped))
                    let expSz = readU32(cmdSlice, at: 44, bigEndian: swapped)
                    if exportsTrieOffset == nil && expSz > 0 {
                        exportsTrieOffset = expOff
                        exportsTrieSize = expSz
                        hasExportsTrie = true
                    }
                    summary = String(format: "export_off 0x%llX (%u B)", expOff, expSz)
                }

            case UInt32(LC_SYMTAB):
                if cmdSlice.count >= 24 {
                    let symOff = UInt64(readU32(cmdSlice, at: 8, bigEndian: swapped))
                    let nsyms = readU32(cmdSlice, at: 12, bigEndian: swapped)
                    let strOff = UInt64(readU32(cmdSlice, at: 16, bigEndian: swapped))
                    let strSz = readU32(cmdSlice, at: 20, bigEndian: swapped)
                    symtabOffset = symOff
                    symtabCount = nsyms
                    strtabOffset = strOff
                    strtabSize = strSz
                    summary = "\(nsyms) symbols, strtab \(strSz) B"
                }

            case lcDisabledModuleLoaderCmd:
                hasDisabledModuleLoaderMarker = true
                summary = "Disabled ModuleLoader load command marker"

            default:
                summary = "\(rawCmdSize) B"
            }

            loadCommands.append(LCMachOLoadCommandInfo(
                index: cmdIndex,
                cmd: rawCmd,
                name: loadCommandName(rawCmd),
                cmdSize: rawCmdSize,
                fileOffset: cmdFileOffset,
                summary: summary
            ))

            cursor += cmdSizeInt
        }

        // Build VM map & Chained Fixups decoder
        let vmMap = LCMachOVMMap(sliceOffset: slice.fileOffset, sliceSize: slice.size, segments: segments)
        let fixupsDecoder: LCMachOChainedFixupsDecoder
        if let fOff = chainedFixupsOffset, let fSize = chainedFixupsSize, fSize > 0 {
            fixupsDecoder = LCMachOChainedFixupsDecoder(
                reader: reader,
                vmMap: vmMap,
                fixupsDataOffset: fOff,
                fixupsDataSize: fSize
            )
            diagnostics.append(contentsOf: fixupsDecoder.diagnostics)
        } else {
            fixupsDecoder = LCMachOChainedFixupsDecoder(vmMap: vmMap)
        }

        // Parse LC_CODE_SIGNATURE (SuperBlob, CodeDirectory, XML/DER Entitlements, CMS Certs, Special Slots)
        let codeSign: LCMachOCodeSignInfo
        if let csOff = codeSigDataOffset, let csSz = codeSigDataSize, csSz > 0 {
            codeSign = parseCodeSignature(
                reader: reader,
                sliceOffset: slice.fileOffset,
                sliceSize: slice.size,
                relativeOffset: csOff,
                size: csSz,
                binaryURL: reader.url,
                bundleRootURL: bundleRootURL,
                probeKernelSignature: !needsSecurityScope && (slice.architectureName == "arm64" || slice.architectureName == "arm64e"),
                diagnostics: &diagnostics
            )
        } else {
            codeSign = .unsigned
        }

        // Inspect security flags & ObjC/Swift metadata presence
        let hasObjCMetadata = !vmMap.sections(named: "__objc_classlist").isEmpty
            || !vmMap.sections(named: "__objc_protolist").isEmpty
            || !vmMap.sections(named: "__objc_catlist").isEmpty
        let hasSwiftMetadata = !vmMap.sections(named: "__swift5_types").isEmpty
            || !vmMap.sections(named: "__swift5_protos").isEmpty
            || !vmMap.sections(named: "__swift5_proto").isEmpty
            || !vmMap.sections(named: "__swift5_assocty").isEmpty
        let isRestricted = segments.contains(where: { $0.name == "__RESTRICT" })
            || segments.flatMap(\.sections).contains(where: { $0.sectionName == "__restrict" })

        let (usesARC, hasStackCanary) = probeHardeningSymbols(
            reader: reader,
            sliceOffset: slice.fileOffset,
            sliceSize: slice.size,
            strtabOffset: strtabOffset,
            strtabSize: strtabSize,
            importedSymbols: fixupsDecoder.importedSymbols
        )

        // Annotate linked dylibs with LiveContainer resolution health
        let annotatedDylibs = evaluateDylibDependencies(
            dylibs: dylibs,
            rpaths: rpaths,
            binaryURL: reader.url,
            bundleRootURL: bundleRootURL
        )

        let header = LCMachOHeaderInfo(
            magic: magic,
            cpuType: cpuType,
            cpuSubtype: cpuSubtype,
            architectureName: slice.architectureName,
            fileType: fileType,
            fileTypeName: fileTypeName(fileType),
            numberOfCommands: ncmds,
            sizeOfCommands: sizeofcmds,
            flags: flags,
            flagNames: headerFlagNames(flags),
            is64Bit: slice.is64Bit,
            isPIE: (flags & UInt32(MH_PIE)) != 0,
            isEncrypted: cryptID != 0,
            cryptID: cryptID,
            uuid: uuidString,
            platformName: platformName,
            minOSVersion: minOSVersion,
            sdkVersion: sdkVersion,
            sourceVersion: sourceVersion,
            entryPointOffset: entryPointOffset,
            hasChainedFixups: hasChainedFixups,
            hasExportsTrie: hasExportsTrie,
            hasCodeSignature: hasCodeSignature,
            hasObjCMetadata: hasObjCMetadata,
            hasSwiftMetadata: hasSwiftMetadata,
            usesARC: usesARC,
            hasStackCanary: hasStackCanary,
            isRestricted: isRestricted,
            hasDisabledModuleLoaderMarker: hasDisabledModuleLoaderMarker
        )

        let findings = runCompatibilityDoctor(
            header: header,
            dylibs: annotatedDylibs,
            codeSign: codeSign
        )

        let overview = LCMachOOverviewResult(
            fileURL: reader.url,
            fileName: reader.url.lastPathComponent,
            fileSize: reader.fileSize,
            slices: allSlices,
            selectedSlice: slice,
            header: header,
            segments: segments,
            loadCommands: loadCommands,
            dylibs: annotatedDylibs,
            rpaths: rpaths,
            codeSign: codeSign,
            compatibilityFindings: findings,
            diagnostics: diagnostics
        )

        return LCMachOParsedSliceContext(
            overview: overview,
            vmMap: vmMap,
            chainedFixups: fixupsDecoder,
            symtabOffset: symtabOffset,
            symtabCount: symtabCount,
            strtabOffset: strtabOffset,
            strtabSize: strtabSize,
            exportsTrieOffset: exportsTrieOffset,
            exportsTrieSize: exportsTrieSize,
            functionStartsOffset: functionStartsOffset,
            functionStartsSize: functionStartsSize
        )
    }

    // MARK: - Segment & Section Parsers

    private static func parseSegment64(_ data: Data, bigEndian: Bool) -> LCMachOSegmentInfo? {
        guard data.count >= 72 else { return nil }
        let name = readFixedString(data, at: 8, maxLen: 16)
        let vmAddr = readU64(data, at: 24, bigEndian: bigEndian)
        let vmSize = readU64(data, at: 32, bigEndian: bigEndian)
        let fileOff = readU64(data, at: 40, bigEndian: bigEndian)
        let fileSize = readU64(data, at: 48, bigEndian: bigEndian)
        let maxProt = readU32(data, at: 56, bigEndian: bigEndian)
        let initProt = readU32(data, at: 60, bigEndian: bigEndian)
        let nsects = min(readU32(data, at: 64, bigEndian: bigEndian), maxSectionsPerSegment)

        var sections: [LCMachOSectionInfo] = []
        sections.reserveCapacity(Int(nsects))
        for i in 0..<Int(nsects) {
            let sOff = 72 + i * 80
            guard sOff + 80 <= data.count else { break }
            let sectName = readFixedString(data, at: sOff, maxLen: 16)
            let segName = readFixedString(data, at: sOff + 16, maxLen: 16)
            let addr = readU64(data, at: sOff + 32, bigEndian: bigEndian)
            let size = readU64(data, at: sOff + 40, bigEndian: bigEndian)
            let offset = UInt64(readU32(data, at: sOff + 48, bigEndian: bigEndian))
            let flags = readU32(data, at: sOff + 64, bigEndian: bigEndian)
            sections.append(LCMachOSectionInfo(
                sectionName: sectName,
                segmentName: segName,
                vmAddress: addr,
                size: size,
                fileOffset: offset,
                flags: flags
            ))
        }

        return LCMachOSegmentInfo(
            name: name,
            vmAddress: vmAddr,
            vmSize: vmSize,
            fileOffset: fileOff,
            fileSize: fileSize,
            maxProtection: maxProt,
            initProtection: initProt,
            protectionString: formatProtection(initProt),
            sections: sections
        )
    }

    private static func parseSegment32(_ data: Data, bigEndian: Bool) -> LCMachOSegmentInfo? {
        guard data.count >= 56 else { return nil }
        let name = readFixedString(data, at: 8, maxLen: 16)
        let vmAddr = UInt64(readU32(data, at: 24, bigEndian: bigEndian))
        let vmSize = UInt64(readU32(data, at: 28, bigEndian: bigEndian))
        let fileOff = UInt64(readU32(data, at: 32, bigEndian: bigEndian))
        let fileSize = UInt64(readU32(data, at: 36, bigEndian: bigEndian))
        let maxProt = readU32(data, at: 40, bigEndian: bigEndian)
        let initProt = readU32(data, at: 44, bigEndian: bigEndian)
        let nsects = min(readU32(data, at: 48, bigEndian: bigEndian), maxSectionsPerSegment)

        var sections: [LCMachOSectionInfo] = []
        sections.reserveCapacity(Int(nsects))
        for i in 0..<Int(nsects) {
            let sOff = 56 + i * 68
            guard sOff + 68 <= data.count else { break }
            let sectName = readFixedString(data, at: sOff, maxLen: 16)
            let segName = readFixedString(data, at: sOff + 16, maxLen: 16)
            let addr = UInt64(readU32(data, at: sOff + 32, bigEndian: bigEndian))
            let size = UInt64(readU32(data, at: sOff + 36, bigEndian: bigEndian))
            let offset = UInt64(readU32(data, at: sOff + 40, bigEndian: bigEndian))
            let flags = readU32(data, at: sOff + 56, bigEndian: bigEndian)
            sections.append(LCMachOSectionInfo(
                sectionName: sectName,
                segmentName: segName,
                vmAddress: addr,
                size: size,
                fileOffset: offset,
                flags: flags
            ))
        }

        return LCMachOSegmentInfo(
            name: name,
            vmAddress: vmAddr,
            vmSize: vmSize,
            fileOffset: fileOff,
            fileSize: fileSize,
            maxProtection: maxProt,
            initProtection: initProt,
            protectionString: formatProtection(initProt),
            sections: sections
        )
    }

    // MARK: - Code Signature & Entitlements Parser

    private static let csSlotAlternateCodeDirectoryBase: UInt32 = 0x1000
    private static let csSlotAlternateCodeDirectoryMax: UInt32 = 0x1005

    private static func parseCodeSignature(
        reader: LCBoundedFileReader,
        sliceOffset: UInt64,
        sliceSize: UInt64,
        relativeOffset: UInt64,
        size: UInt64,
        binaryURL: URL,
        bundleRootURL: URL? = nil,
        probeKernelSignature: Bool,
        diagnostics: inout [String]
    ) -> LCMachOCodeSignInfo {
        guard size >= 12, size <= UInt64(LCBoundedFileReader.maxSingleReadBytes),
              let data = try? reader.readSliceData(
                  sliceOffset: sliceOffset,
                  sliceSize: sliceSize,
                  relativeOffset: relativeOffset,
                  count: Int(size)
              ) else {
            diagnostics.append("LC_CODE_SIGNATURE blob exceeds slice bounds or safe read cap.")
            return .unsigned
        }

        let superMagic = readU32(data, at: 0, bigEndian: true)
        guard superMagic == csMagicEmbeddedSignature else {
            return .unsigned
        }
        let blobCount = min(Int(readU32(data, at: 8, bigEndian: true)), 64)

        var identifier: String?
        var teamIdentifier: String?
        var cdHashHex: String?
        var hashTypeName: String?
        var selectedHashRank: UInt8 = 0
        var selectedCDOffset: Int?
        var selectedCDLength: Int?
        var csFlags: UInt32 = 0
        var entitlementsXML: String?
        var entitlementsSummary: [(key: String, value: String)] = []
        var hasDER = false
        var derSize = 0
        var derEntitlementsXML: String?
        var derEntitlementsDict: [String: Any]?
        var hasCMS = false
        var cmsSize = 0
        var cmsPayload: Data?

        for idx in 0..<blobCount {
            let indexPos = 12 + idx * 8
            guard indexPos + 8 <= data.count else { break }
            let slotType = readU32(data, at: indexPos, bigEndian: true)
            let blobOffset = Int(readU32(data, at: indexPos + 4, bigEndian: true))
            guard blobOffset >= 12, blobOffset + 8 <= data.count else { continue }

            let blobMagic = readU32(data, at: blobOffset, bigEndian: true)
            let blobLen = Int(readU32(data, at: blobOffset + 4, bigEndian: true))
            guard blobLen >= 8, blobOffset + blobLen <= data.count else { continue }

            let isCodeDirSlot = slotType == csSlotCodeDirectory
                || (slotType >= csSlotAlternateCodeDirectoryBase && slotType < csSlotAlternateCodeDirectoryMax)

            if isCodeDirSlot && blobMagic == csMagicCodeDirectory && blobLen >= 44 {
                let version = readU32(data, at: blobOffset + 8, bigEndian: true)
                let flags = readU32(data, at: blobOffset + 12, bigEndian: true)
                let identOffset = Int(readU32(data, at: blobOffset + 20, bigEndian: true))
                let hashType = data[blobOffset + 37]
                // Prefer SHA-256 / SHA-384 alternate CodeDirectory over SHA-1 primary
                let hashRank: UInt8 = (hashType == 2 || hashType == 3) ? 3 : (hashType == 4 ? 4 : 1)
                if hashRank >= selectedHashRank {
                    selectedHashRank = hashRank
                    selectedCDOffset = blobOffset
                    selectedCDLength = blobLen
                    csFlags = flags
                    hashTypeName = codeSignHashName(hashType)

                    if identOffset > 0 && blobOffset + identOffset < blobOffset + blobLen {
                        identifier = data.lcReadCString(at: blobOffset + identOffset, maxLength: blobLen - identOffset)
                    }
                    if version >= 0x20200, blobLen >= 52 {
                        let teamOffset = Int(readU32(data, at: blobOffset + 48, bigEndian: true))
                        if teamOffset > 0 && blobOffset + teamOffset < blobOffset + blobLen {
                            let rawTeam = data.lcReadCString(at: blobOffset + teamOffset, maxLength: blobLen - teamOffset)
                            if !rawTeam.isEmpty { teamIdentifier = rawTeam }
                        }
                    }
                    let cdSlice = data[blobOffset..<(blobOffset + blobLen)]
                    switch hashType {
                    case 1:
                        cdHashHex = Insecure.SHA1.hash(data: cdSlice).map { String(format: "%02x", $0) }.joined()
                    case 4:
                        cdHashHex = SHA384.hash(data: cdSlice).prefix(20).map { String(format: "%02x", $0) }.joined()
                    default:
                        cdHashHex = SHA256.hash(data: cdSlice).prefix(20).map { String(format: "%02x", $0) }.joined()
                    }
                }
            } else if slotType == csSlotEntitlements && blobMagic == csMagicEntitlements && blobLen > 8 {
                let xmlData = Data(data[(blobOffset + 8)..<(blobOffset + blobLen)])
                entitlementsXML = String(data: xmlData, encoding: .utf8)
                if let plist = try? PropertyListSerialization.propertyList(from: xmlData, format: nil) as? [String: Any] {
                    entitlementsSummary = plist.keys.sorted().map { key in
                        (key: key, value: summarizeEntitlementValue(plist[key]))
                    }
                }
            } else if slotType == csSlotDEREntitlements && blobMagic == csMagicDEREntitlements && blobLen > 8 {
                hasDER = true
                derSize = blobLen - 8
                let derPayload = Data(data[(blobOffset + 8)..<(blobOffset + blobLen)])
                if let decoded = decodeDEREntitlements(derPayload) {
                    derEntitlementsXML = decoded.xml
                    derEntitlementsDict = decoded.dict
                }
            } else if slotType == csSlotSignature && blobMagic == csMagicBlobWrapper {
                cmsSize = max(0, blobLen - 8)
                hasCMS = cmsSize > 0
                if hasCMS {
                    cmsPayload = Data(data[(blobOffset + 8)..<(blobOffset + blobLen)])
                }
            }
        }

        // Merge any entitlement keys present in DER entitlements that are missing from XML summary
        if let derDict = derEntitlementsDict, !derDict.isEmpty {
            let existingKeys = Set(entitlementsSummary.map(\.key))
            var merged = entitlementsSummary
            for key in derDict.keys.sorted() where !existingKeys.contains(key) {
                merged.append((key: key, value: summarizeEntitlementValue(derDict[key])))
            }
            entitlementsSummary = merged.sorted { $0.key < $1.key }
        }

        let cmsCerts = cmsPayload.map { LCMachOCMSParser.parseCMSCertificates(from: $0) } ?? []
        let effectiveBundleRoot: URL? = {
            let parent = binaryURL.deletingLastPathComponent()
            let parentExt = parent.pathExtension.lowercased()
            if parentExt == "app" || parentExt == "framework" || parentExt == "appex" || parentExt == "bundle" || parentExt == "xctest" {
                return parent
            }
            // Handle versioned frameworks (e.g. Foo.framework/Versions/A/Foo)
            let grandParent = parent.deletingLastPathComponent()
            if grandParent.lastPathComponent == "Versions" {
                let greatGrandParent = grandParent.deletingLastPathComponent()
                if greatGrandParent.pathExtension.lowercased() == "framework" {
                    let fm = FileManager.default
                    if fm.fileExists(atPath: parent.appendingPathComponent("_CodeSignature/CodeResources").path)
                        || fm.fileExists(atPath: parent.appendingPathComponent("Info.plist").path) {
                        return parent
                    }
                    return greatGrandParent
                }
            }
            // Handle macOS-style bundles (Foo.app/Contents/MacOS/Foo)
            if parent.lastPathComponent == "MacOS" && grandParent.lastPathComponent == "Contents" {
                return grandParent
            }
            // Standalone dylibs (e.g. Frameworks/libfoo.dylib) do not own the host app's Info.plist;
            // only fall back to bundleRootURL if the binary sits directly inside bundleRootURL.
            if let bundleRootURL,
               parent.standardizedFileURL.path == bundleRootURL.standardizedFileURL.path {
                return bundleRootURL
            }
            return nil
        }()
        let slotChecks: [LCMachOCodeDirectorySlotCheck]
        if let cdOff = selectedCDOffset, let cdLen = selectedCDLength {
            slotChecks = LCMachOCMSParser.verifyCodeDirectorySpecialSlots(
                superBlobData: data,
                codeDirectoryOffset: cdOff,
                codeDirectoryLength: cdLen,
                bundleRootURL: effectiveBundleRoot
            )
        } else {
            slotChecks = []
        }

        let isAdHoc = (csFlags & 0x0002) != 0
        let kernelValid: Bool?
        if probeKernelSignature {
            kernelValid = binaryURL.path.withCString { checkCodeSignature($0) }
        } else {
            kernelValid = nil
        }

        return LCMachOCodeSignInfo(
            isSigned: identifier != nil || hasCMS || isAdHoc,
            isAdHoc: isAdHoc,
            identifier: identifier,
            teamIdentifier: teamIdentifier,
            cdHashHex: cdHashHex,
            hashTypeName: hashTypeName,
            flags: csFlags,
            flagNames: codeSignFlagNames(csFlags),
            entitlementsXML: entitlementsXML,
            entitlementsSummary: entitlementsSummary,
            hasDEREntitlements: hasDER,
            derEntitlementsSize: derSize,
            derEntitlementsXML: derEntitlementsXML,
            hasCMSSignature: hasCMS,
            cmsSignatureSize: cmsSize,
            kernelSignatureValid: kernelValid,
            cmsSignerCertificates: cmsCerts,
            codeDirectorySlotChecks: slotChecks
        )
    }
}
