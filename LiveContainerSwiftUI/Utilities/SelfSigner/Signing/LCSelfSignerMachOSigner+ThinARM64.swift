//
//  LCSelfSignerMachOSigner+ThinARM64.swift
//  LiveContainerSwiftUI
//
//  Streaming low-RAM thin ARM64 Mach-O header parsing, page hashing,
//  in-place load-command patching, and file I/O helpers.
//

import Foundation
import CryptoKit

extension MachOSigner {

    // MARK: - Thin ARM64 Mach-O Implementation (Streaming / Low-RAM)

    private static let streamChunkSize = 1 << 20 // 1 MiB
    private static let maxSuperBlobReadBytes = 16 * 1024 * 1024

    internal struct Segment64 {
        let vmsize: UInt64
        let fileoff: UInt64
        let filesize: UInt64
        let cmdOffset: Int
    }

    internal struct SignatureCommand {
        let cmdOffset: Int
        let dataoff: UInt32
        let datasize: UInt32
    }

    internal struct ParsedThinMachO {
        let filetype: UInt32
        let ncmds: UInt32
        let sizeofcmds: UInt32
        let text: Segment64
        let linkedit: Segment64
        let lastFileOff: UInt64
        let firstSectionOffset: UInt32?
        let signature: SignatureCommand?
        let uuid: String?
    }

    internal static func locateARM64Slice(in handle: FileHandle) -> (offset: UInt64, size: UInt64)? {
        guard let fileSize = try? handle.seekToEnd(), fileSize >= 8,
              let head = try? readExact(from: handle, at: 0, count: 8) else {
            return nil
        }

        if readUInt32LE(head, at: 0) == mhMagic64 {
            guard fileSize >= 32, readUInt32LE(head, at: 4) == cpuTypeARM64 else { return nil }
            return (0, fileSize)
        }

        if readUInt32BE(head, at: 0) == fatMagicBig {
            let nfat = Int(readUInt32BE(head, at: 4))
            let fatHeaderSize = 8 + nfat * 20
            guard nfat >= 1, nfat <= 32, UInt64(fatHeaderSize) <= fileSize,
                  let fatHeader = try? readExact(from: handle, at: 0, count: fatHeaderSize) else {
                return nil
            }
            for i in 0..<nfat {
                let base = 8 + i * 20
                let cpu = readUInt32BE(fatHeader, at: base)
                let off = UInt64(readUInt32BE(fatHeader, at: base + 8))
                let size = UInt64(readUInt32BE(fatHeader, at: base + 12))
                if cpu == cpuTypeARM64, size >= 32, off + size <= fileSize {
                    return (off, size)
                }
            }
        }
        return nil
    }

    internal static func readHeaderAndCommands(
        from handle: FileHandle,
        sliceOffset: UInt64,
        sliceSize: UInt64
    ) throws -> Data {
        guard sliceSize >= 32 else {
            throw LCSelfSignerError.signingFailed("Truncated Mach-O header.")
        }
        let header = try readExact(from: handle, at: sliceOffset, count: 32)
        let magic = readUInt32LE(header, at: 0)
        guard magic == mhMagic64 else {
            throw LCSelfSignerError.signingFailed("Unsupported Mach-O format (only 64-bit ARM64 binaries are supported).")
        }
        let cpuType = readUInt32LE(header, at: 4)
        guard cpuType == cpuTypeARM64 else {
            throw LCSelfSignerError.signingFailed("Unsupported Mach-O CPU architecture (\(String(format: "0x%x", cpuType))).")
        }
        let sizeofcmds = readUInt32LE(header, at: 20)
        let commandsEnd = 32 + UInt64(sizeofcmds)
        guard commandsEnd <= sliceSize, commandsEnd <= 32 * 1024 * 1024 else {
            throw LCSelfSignerError.signingFailed("Mach-O load commands extend past end of file.")
        }
        return try readExact(from: handle, at: sliceOffset, count: Int(commandsEnd))
    }

    internal static func readCodeSignatureSuperBlob(at url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let slice = locateARM64Slice(in: handle),
              let headerData = try? readHeaderAndCommands(from: handle, sliceOffset: slice.offset, sliceSize: slice.size),
              let parsed = try? parseThinMachOHeader(headerData, sliceSize: slice.size),
              let sig = parsed.signature else {
            return nil
        }
        let sigOffset = UInt64(sig.dataoff)
        let sigSize = UInt64(sig.datasize)
        guard sigSize >= 12,
              sigSize <= UInt64(maxSuperBlobReadBytes),
              sigOffset + sigSize <= slice.size else {
            return nil
        }
        return try? readExact(from: handle, at: slice.offset + sigOffset, count: Int(sigSize))
    }

    internal static func extractSubBlob(
        from superBlob: Data,
        slotType targetSlot: UInt32,
        expectedMagic: UInt32
    ) -> Data? {
        guard superBlob.count >= 12,
              readUInt32BE(superBlob, at: 0) == csMagicEmbeddedSignature else {
            return nil
        }
        let count = Int(readUInt32BE(superBlob, at: 8))
        guard 12 + count * 8 <= superBlob.count else { return nil }

        for i in 0..<count {
            let slotType = readUInt32BE(superBlob, at: 12 + i * 8)
            let offset = Int(readUInt32BE(superBlob, at: 16 + i * 8))
            if slotType == targetSlot, offset + 8 <= superBlob.count {
                let magic = readUInt32BE(superBlob, at: offset)
                let length = Int(readUInt32BE(superBlob, at: offset + 4))
                if magic == expectedMagic, length >= 8, offset + length <= superBlob.count {
                    return superBlob.subdata(in: (offset + 8)..<(offset + length))
                }
            }
        }
        return nil
    }

    internal static func parseThinMachOHeader(_ headerAndCommands: Data, sliceSize: UInt64) throws -> ParsedThinMachO {
        guard headerAndCommands.count >= 32 else {
            throw LCSelfSignerError.signingFailed("Truncated Mach-O header.")
        }
        let magic = readUInt32LE(headerAndCommands, at: 0)
        guard magic == mhMagic64 else {
            throw LCSelfSignerError.signingFailed("Unsupported Mach-O format (only 64-bit ARM64 binaries are supported).")
        }
        let cpuType = readUInt32LE(headerAndCommands, at: 4)
        guard cpuType == cpuTypeARM64 else {
            throw LCSelfSignerError.signingFailed("Unsupported Mach-O CPU architecture (\(String(format: "0x%x", cpuType))).")
        }

        let filetype = readUInt32LE(headerAndCommands, at: 12)
        let ncmds = readUInt32LE(headerAndCommands, at: 16)
        let sizeofcmds = readUInt32LE(headerAndCommands, at: 20)
        let commandsEnd = 32 + Int(sizeofcmds)
        guard commandsEnd <= headerAndCommands.count, UInt64(commandsEnd) <= sliceSize else {
            throw LCSelfSignerError.signingFailed("Mach-O load commands extend past end of file.")
        }

        var textSeg: Segment64?
        var linkeditSeg: Segment64?
        var lastFileOff: UInt64 = 0
        var firstSection: UInt32?
        var signatureCmd: SignatureCommand?
        var uuidString: String?

        var offset = 32
        for _ in 0..<ncmds {
            guard offset + 8 <= commandsEnd else {
                throw LCSelfSignerError.signingFailed("Truncated Mach-O load command.")
            }
            let cmd = readUInt32LE(headerAndCommands, at: offset)
            let cmdsize = Int(readUInt32LE(headerAndCommands, at: offset + 4))
            guard cmdsize >= 8, offset + cmdsize <= commandsEnd else {
                throw LCSelfSignerError.signingFailed("Invalid Mach-O load command size.")
            }

            if cmd == lcSegment64 && cmdsize >= 72 {
                let segNameData = headerAndCommands.subdata(in: (offset + 8)..<(offset + 24))
                let segName = String(decoding: segNameData.prefix { $0 != 0 }, as: UTF8.self)
                let vmsize = readUInt64LE(headerAndCommands, at: offset + 32)
                let fileoff = readUInt64LE(headerAndCommands, at: offset + 40)
                let filesize = readUInt64LE(headerAndCommands, at: offset + 48)
                let nsects = Int(readUInt32LE(headerAndCommands, at: offset + 64))

                let seg = Segment64(vmsize: vmsize, fileoff: fileoff, filesize: filesize, cmdOffset: offset)
                if filesize > 0 {
                    lastFileOff = max(lastFileOff, fileoff)
                }

                for sIdx in 0..<nsects {
                    let sOff = offset + 72 + sIdx * 80
                    if sOff + 80 > offset + cmdsize { break }
                    let sectFileOff = readUInt32LE(headerAndCommands, at: sOff + 48)
                    if sectFileOff > 0 {
                        firstSection = firstSection.map { min($0, sectFileOff) } ?? sectFileOff
                    }
                }

                if segName == "__TEXT" {
                    textSeg = seg
                } else if segName == "__LINKEDIT" {
                    linkeditSeg = seg
                }
            } else if cmd == lcCodeSignature && cmdsize >= 16 {
                let dataoff = readUInt32LE(headerAndCommands, at: offset + 8)
                let datasize = readUInt32LE(headerAndCommands, at: offset + 12)
                signatureCmd = SignatureCommand(cmdOffset: offset, dataoff: dataoff, datasize: datasize)
            } else if cmd == lcUUID && cmdsize >= 24 {
                let rawUUID = headerAndCommands.subdata(in: (offset + 8)..<(offset + 24))
                uuidString = rawUUID.map { String(format: "%02X", $0) }.joined()
            }

            offset += cmdsize
        }

        guard let text = textSeg else {
            throw LCSelfSignerError.signingFailed("Mach-O binary has no __TEXT segment.")
        }
        guard let linkedit = linkeditSeg else {
            throw LCSelfSignerError.signingFailed("Mach-O binary has no __LINKEDIT segment.")
        }

        return ParsedThinMachO(
            filetype: filetype,
            ncmds: ncmds,
            sizeofcmds: sizeofcmds,
            text: text,
            linkedit: linkedit,
            lastFileOff: lastFileOff,
            firstSectionOffset: firstSection,
            signature: signatureCmd,
            uuid: uuidString
        )
    }

    internal static func signThinARM64Slice(
        sourceHandle: FileHandle,
        sliceOffset: UInt64,
        sliceSize: UInt64,
        destinationURL: URL,
        target: MachOSignTarget,
        identity: SigningIdentity
    ) throws -> UInt64 {
        var headerAndCommands = try readHeaderAndCommands(
            from: sourceHandle,
            sliceOffset: sliceOffset,
            sliceSize: sliceSize
        )
        let mach = try parseThinMachOHeader(headerAndCommands, sliceSize: sliceSize)

        guard mach.linkedit.fileoff == mach.lastFileOff else {
            throw LCSelfSignerError.signingFailed("__LINKEDIT is not the final segment in '\(target.identifier)'.")
        }

        let linkeditEnd = mach.linkedit.fileoff + mach.linkedit.filesize
        guard linkeditEnd <= sliceSize else {
            throw LCSelfSignerError.signingFailed("__LINKEDIT extends past end of '\(target.identifier)'.")
        }

        let codeEndU64: UInt64
        if let sig = mach.signature {
            if sig.dataoff == 0 && sig.datasize == 0 {
                // Empty LC_CODE_SIGNATURE placeholder: treat as fresh signature at __LINKEDIT end,
                // tolerating harmless trailing zero-padding up to sliceSize.
                if linkeditEnd < sliceSize {
                    guard try isAllZeroRange(in: sourceHandle, start: sliceOffset + linkeditEnd, end: sliceOffset + sliceSize) else {
                        throw LCSelfSignerError.signingFailed("Binary '\(target.identifier)' has trailing data past __LINKEDIT.")
                    }
                }
                codeEndU64 = linkeditEnd
            } else {
                let sigStart = UInt64(sig.dataoff)
                let sigEnd = sigStart + UInt64(sig.datasize)
                if sigEnd == sliceSize && linkeditEnd == sliceSize {
                    codeEndU64 = sigStart
                } else if sigStart >= mach.linkedit.fileoff && sigEnd <= sliceSize {
                    if sigEnd < sliceSize {
                        guard try isAllZeroRange(in: sourceHandle, start: sliceOffset + sigEnd, end: sliceOffset + sliceSize) else {
                            throw LCSelfSignerError.signingFailed("Existing code signature is not at the end of '\(target.identifier)'.")
                        }
                    }
                    codeEndU64 = sigStart
                } else {
                    throw LCSelfSignerError.signingFailed("Invalid existing LC_CODE_SIGNATURE bounds in '\(target.identifier)'.")
                }
            }
        } else {
            if linkeditEnd < sliceSize {
                guard try isAllZeroRange(in: sourceHandle, start: sliceOffset + linkeditEnd, end: sliceOffset + sliceSize) else {
                    throw LCSelfSignerError.signingFailed("Binary '\(target.identifier)' has trailing data past __LINKEDIT.")
                }
            }
            codeEndU64 = linkeditEnd
        }

        guard codeEndU64 >= UInt64(32 + mach.sizeofcmds),
              codeEndU64 >= mach.linkedit.fileoff,
              codeEndU64 <= UInt64(UInt32.max) else {
            throw LCSelfSignerError.signingFailed("Invalid code bounds in '\(target.identifier)'.")
        }

        let codeEnd = Int(codeEndU64)
        let dataoff = (codeEnd + 15) & ~15
        guard dataoff <= Int(UInt32.max) else {
            throw LCSelfSignerError.signingFailed("Binary '\(target.identifier)' exceeds 4 GiB codeLimit.")
        }

        // Build special blobs and special slot hashes.
        let reqBlob = buildRequirementsBlob(identifier: target.identifier, commonName: identity.commonName)
        var specialHashes: [UInt32: Data] = [
            slotRequirements: sha256(reqBlob)
        ]
        var staticBlobs: [(slot: UInt32, payload: Data)] = [
            (slotRequirements, reqBlob)
        ]

        if let infoData = target.infoPlistData {
            specialHashes[slotInfo] = sha256(infoData)
        }
        if let resData = target.codeResourcesData {
            specialHashes[slotResources] = sha256(resData)
        }

        if let entitlements = target.entitlements {
            let xmlPlistData = try PropertyListSerialization.data(
                fromPropertyList: entitlements,
                format: .xml,
                options: 0
            )
            let xmlBlob = wrapBlob(magic: csMagicEntitlements, payload: xmlPlistData)
            let derPayload = try DERCodec.encodeCoreEntitlements(entitlements)
            let derBlob = wrapBlob(magic: csMagicDEREntitlements, payload: derPayload)

            specialHashes[slotEntitlements] = sha256(xmlBlob)
            specialHashes[slotDEREntitlements] = sha256(derBlob)
            staticBlobs.append((slotEntitlements, xmlBlob))
            staticBlobs.append((slotDEREntitlements, derBlob))
        }

        // Exec segment flags: set CS_EXECSEG_ALLOW_UNSIGNED ONLY when get-task-allow == true.
        var execFlags: UInt64 = 0
        if mach.filetype == mhExecute {
            execFlags = csExecSegMainBinary
            if let ents = target.entitlements {
                if isEntitlementTrue(ents["get-task-allow"]) {
                    execFlags |= csExecSegAllowUnsigned
                }
                if isEntitlementTrue(ents["com.apple.private.amfi.can-load-cdhash"]) {
                    execFlags |= csExecSegCanLoadCDHash
                }
                if isEntitlementTrue(ents["com.apple.private.amfi.can-execute-cdhash"]) {
                    execFlags |= csExecSegCanExecCDHash
                }
            }
        }

        let execBase = mach.text.fileoff
        let execLimit = mach.text.fileoff + mach.text.filesize
        let pageCount = (dataoff + pageSize - 1) / pageSize
        let signingDate = Date()

        // Measure exact signature SuperBlob size using a blank CMS structure.
        let blankCD = buildCodeDirectory(
            identifier: target.identifier,
            teamID: identity.teamID,
            codeLimit: UInt32(dataoff),
            specialHashes: specialHashes,
            pageCount: pageCount,
            pageHashesData: Data(repeating: 0, count: pageCount * 32),
            execBase: execBase,
            execLimit: execLimit,
            execFlags: execFlags
        )
        let blankCMS = try buildCMSSignedData(
            codeDirectory: blankCD,
            identity: identity,
            signingDate: signingDate,
            performSign: false
        )
        let wrapperLen = 8 + blankCMS.count
        let totalBlobCount = staticBlobs.count + 2 // + CodeDirectory + Signature wrapper
        let rawSuperBlobLen = 12 + 8 * totalBlobCount + blankCD.count + wrapperLen
            + staticBlobs.reduce(0) { $0 + $1.payload.count }
        let alignedSigSize = (rawSuperBlobLen + 15) & ~15

        // Stream-copy [0..<codeEnd] + alignment padding to destination file in 1 MiB chunks.
        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            throw LCSelfSignerError.signingFailed("Could not create temporary output for '\(target.identifier)'.")
        }
        let destHandle = try FileHandle(forUpdating: destinationURL)
        defer { try? destHandle.close() }

        try copyRange(from: sourceHandle, offset: sliceOffset, length: codeEndU64, to: destHandle)
        if dataoff > codeEnd {
            try writeZeroPadding(to: destHandle, count: dataoff - codeEnd)
        }

        // Patch Mach-O header and __LINKEDIT load commands in-place on the temp file.
        if let sig = mach.signature {
            writeUInt32LE(&headerAndCommands, UInt32(dataoff), at: sig.cmdOffset + 8)
            writeUInt32LE(&headerAndCommands, UInt32(alignedSigSize), at: sig.cmdOffset + 12)
        } else {
            let insertAt = 32 + Int(mach.sizeofcmds)
            guard let firstSec = mach.firstSectionOffset,
                  Int(firstSec) >= insertAt + 16,
                  dataoff >= insertAt + 16 else {
                throw LCSelfSignerError.signingFailed("No header padding space for LC_CODE_SIGNATURE in '\(target.identifier)'.")
            }
            headerAndCommands.append(Data(repeating: 0, count: 16))
            writeUInt32LE(&headerAndCommands, mach.ncmds + 1, at: 16)
            writeUInt32LE(&headerAndCommands, mach.sizeofcmds + 16, at: 20)
            writeUInt32LE(&headerAndCommands, lcCodeSignature, at: insertAt)
            writeUInt32LE(&headerAndCommands, 16, at: insertAt + 4)
            writeUInt32LE(&headerAndCommands, UInt32(dataoff), at: insertAt + 8)
            writeUInt32LE(&headerAndCommands, UInt32(alignedSigSize), at: insertAt + 12)
        }

        let newLinkeditFileSize = UInt64(dataoff) - mach.linkedit.fileoff + UInt64(alignedSigSize)
        let alignedVMSize = (newLinkeditFileSize + 16383) & ~16383
        let newLinkeditVMSize = max(mach.linkedit.vmsize, alignedVMSize)
        writeUInt64LE(&headerAndCommands, newLinkeditVMSize, at: mach.linkedit.cmdOffset + 32)
        writeUInt64LE(&headerAndCommands, newLinkeditFileSize, at: mach.linkedit.cmdOffset + 48)

        try destHandle.seek(toOffset: 0)
        try destHandle.write(contentsOf: headerAndCommands)

        // Stream-hash every 16 KiB page of the patched binary up to dataoff in 1 MiB batches.
        try destHandle.seek(toOffset: 0)
        var pageHashesData = Data()
        pageHashesData.reserveCapacity(pageCount * 32)
        let hashBatchSize = 64 * pageSize // 1 MiB (exact multiple of 16 KiB)
        var remaining = dataoff
        var carry = Data()
        carry.reserveCapacity(pageSize)

        while remaining > 0 {
            try autoreleasepool {
                let toRead = min(hashBatchSize, remaining)
                guard let chunk = try destHandle.read(upToCount: toRead), !chunk.isEmpty else {
                    throw LCSelfSignerError.signingFailed("Unexpected EOF while hashing '\(target.identifier)'.")
                }
                remaining -= chunk.count

                let buffer: Data
                if carry.isEmpty {
                    buffer = chunk
                } else {
                    var combined = Data(capacity: carry.count + chunk.count)
                    combined.append(carry)
                    combined.append(chunk)
                    carry.removeAll(keepingCapacity: true)
                    buffer = combined
                }

                let fullPages = buffer.count / pageSize
                let consumed = fullPages * pageSize
                if fullPages > 0 {
                    buffer.withUnsafeBytes { rawBuf in
                        guard let base = rawBuf.baseAddress else { return }
                        for i in 0..<fullPages {
                            let slice = UnsafeRawBufferPointer(start: base.advanced(by: i * pageSize), count: pageSize)
                            let digest = SHA256.hash(data: slice)
                            digest.withUnsafeBytes { pageHashesData.append(contentsOf: $0) }
                        }
                    }
                }
                if consumed < buffer.count {
                    carry.append(buffer[consumed...])
                }
            }
        }
        if !carry.isEmpty {
            let digest = SHA256.hash(data: carry)
            digest.withUnsafeBytes { pageHashesData.append(contentsOf: $0) }
        }
        guard pageHashesData.count == pageCount * 32 else {
            throw LCSelfSignerError.signingFailed("Page hash count mismatch while signing '\(target.identifier)'.")
        }

        // Build final CodeDirectory, CMS SignedData, and SuperBlob.
        let finalCD = buildCodeDirectory(
            identifier: target.identifier,
            teamID: identity.teamID,
            codeLimit: UInt32(dataoff),
            specialHashes: specialHashes,
            pageCount: pageCount,
            pageHashesData: pageHashesData,
            execBase: execBase,
            execLimit: execLimit,
            execFlags: execFlags
        )
        let finalCMS = try buildCMSSignedData(
            codeDirectory: finalCD,
            identity: identity,
            signingDate: signingDate,
            performSign: true
        )
        let sigWrapperBlob = wrapBlob(magic: csMagicBlobWrapper, payload: finalCMS)

        var finalBlobs = staticBlobs
        finalBlobs.append((slotCodeDirectory, finalCD))
        finalBlobs.append((slotSignature, sigWrapperBlob))

        var superBlob = buildSuperBlob(finalBlobs)
        let paddingNeeded = alignedSigSize - superBlob.count
        guard paddingNeeded >= 0 else {
            throw LCSelfSignerError.signingFailed(
                "Final code signature for '\(target.identifier)' exceeded reserved size (\(superBlob.count) > \(alignedSigSize))."
            )
        }
        if paddingNeeded > 0 {
            superBlob.append(Data(repeating: 0, count: paddingNeeded))
        }

        try destHandle.seek(toOffset: UInt64(dataoff))
        try destHandle.write(contentsOf: superBlob)
        try destHandle.close()

        return UInt64(dataoff + alignedSigSize)
    }

    // MARK: - Streaming File I/O Helpers

    internal static func readExact(from handle: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try handle.seek(toOffset: offset)
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                throw LCSelfSignerError.signingFailed("Unexpected EOF reading Mach-O data at offset \(offset).")
            }
            result.append(chunk)
        }
        return result
    }

    internal static func copyRange(
        from source: FileHandle,
        offset: UInt64,
        length: UInt64,
        to destination: FileHandle
    ) throws {
        try source.seek(toOffset: offset)
        var remaining = length
        while remaining > 0 {
            try autoreleasepool {
                let toRead = Int(min(UInt64(streamChunkSize), remaining))
                guard let chunk = try source.read(upToCount: toRead), !chunk.isEmpty else {
                    throw LCSelfSignerError.signingFailed("Unexpected EOF while streaming Mach-O binary.")
                }
                try destination.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
        }
    }

    internal static func writeZeroPadding(to handle: FileHandle, count: Int) throws {
        var remaining = count
        while remaining > 0 {
            let chunkLen = min(remaining, 65536)
            try handle.write(contentsOf: Data(repeating: 0, count: chunkLen))
            remaining -= chunkLen
        }
    }

    private static func isAllZeroRange(in handle: FileHandle, start: UInt64, end: UInt64) throws -> Bool {
        guard start <= end else { return false }
        if start == end { return true }
        try handle.seek(toOffset: start)
        var remaining = end - start
        while remaining > 0 {
            let allZero: Bool = try autoreleasepool {
                let toRead = Int(min(UInt64(65536), remaining))
                guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                    throw LCSelfSignerError.signingFailed("Unexpected EOF while checking trailing padding.")
                }
                remaining -= UInt64(chunk.count)
                return chunk.allSatisfy { $0 == 0 }
            }
            if !allZero { return false }
        }
        return true
    }

    internal static func replaceSignedBinaryAtomically(tempURL: URL, targetURL: URL) throws {
        let fm = FileManager.default
        let existingPerms = (try? fm.attributesOfItem(atPath: targetURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        let targetPerms = existingPerms | 0o755
        try? fm.setAttributes([.posixPermissions: targetPerms], ofItemAtPath: tempURL.path)
        _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL, backupItemName: nil, options: [])
        try? fm.setAttributes([.posixPermissions: targetPerms], ofItemAtPath: targetURL.path)
    }
}
