//
//  LCMachOBinaryEngine.swift
//  LiveContainerSwiftUI
//
//  Pure Swift 6 Mach-O 64-bit / FAT slice parser, binary patching models,
//  and `LCBinaryPatchError` definitions.
//

import Foundation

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
