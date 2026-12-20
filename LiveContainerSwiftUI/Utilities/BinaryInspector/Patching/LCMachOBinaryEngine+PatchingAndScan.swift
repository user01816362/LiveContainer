//
//  LCMachOBinaryEngine+PatchingAndScan.swift
//  LiveContainerSwiftUI
//
//  Atomic Mach-O binary patch transactions, backup helpers, streaming
//  `__TEXT` hex pattern scanning, preset encoding, and ARM64 disassembly helpers.
//

import CryptoKit
import Darwin
import Foundation

extension LCMachOBinaryEngine {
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
}
