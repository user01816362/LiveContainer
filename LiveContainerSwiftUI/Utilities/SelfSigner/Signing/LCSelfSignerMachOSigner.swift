//
//  LCSelfSignerMachOSigner.swift
//  LiveContainerSwiftUI
//
//  Native Mach-O code signing entrypoints, FAT slice dispatch,
//  sealed-slot verification, and binary layout constants.
//

import Foundation
import CryptoKit

// MARK: - Mach-O Native Code Signer

internal struct MachOSignTarget {
    let identifier: String
    let entitlements: [String: Any]?
    let infoPlistData: Data?
    let codeResourcesData: Data?
}

internal enum MachOSigner {
    internal static let pageShift: UInt8 = 14
    internal static let pageSize: Int = 1 << 14

    internal static let mhMagic64: UInt32 = 0xFEEDFACF
    internal static let fatMagicBig: UInt32 = 0xCAFEBABE
    private static let fatMagic64Big: UInt32 = 0xCAFEBABF
    internal static let cpuTypeARM64: UInt32 = 0x0100000C
    private static let cpuTypeAppleGPU: UInt32 = 0x01000013
    internal static let mhExecute: UInt32 = 0x2

    internal static let lcSegment64: UInt32 = 0x19
    internal static let lcUUID: UInt32 = 0x1B
    internal static let lcCodeSignature: UInt32 = 0x1D

    internal static let csMagicRequirement: UInt32 = 0xFADE0C00
    internal static let csMagicRequirements: UInt32 = 0xFADE0C01
    internal static let csMagicCodeDirectory: UInt32 = 0xFADE0C02
    internal static let csMagicEmbeddedSignature: UInt32 = 0xFADE0CC0
    internal static let csMagicEntitlements: UInt32 = 0xFADE7171
    internal static let csMagicDEREntitlements: UInt32 = 0xFADE7172
    internal static let csMagicBlobWrapper: UInt32 = 0xFADE0B01

    internal static let slotCodeDirectory: UInt32 = 0
    internal static let slotInfo: UInt32 = 1
    internal static let slotRequirements: UInt32 = 2
    internal static let slotResources: UInt32 = 3
    internal static let slotEntitlements: UInt32 = 5
    internal static let slotDEREntitlements: UInt32 = 7
    internal static let slotSignature: UInt32 = 0x10000

    internal static let csExecSegMainBinary: UInt64 = 0x1
    internal static let csExecSegAllowUnsigned: UInt64 = 0x10
    internal static let csExecSegCanLoadCDHash: UInt64 = 0x100
    internal static let csExecSegCanExecCDHash: UInt64 = 0x200

    static func isSignableMachOFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 32), header.count >= 8 else { return false }

        let beMagic = readUInt32BE(header, at: 0)
        if beMagic == fatMagicBig {
            // Distinguish Universal Mach-O binaries from Java .class files (bytecode version >= 45).
            let nfatArch = readUInt32BE(header, at: 4)
            return nfatArch >= 1 && nfatArch <= 32
        }

        guard header.count >= 32 else { return false }
        let leMagic = readUInt32LE(header, at: 0)
        if leMagic == mhMagic64 {
            let cpuType = readUInt32LE(header, at: 4)
            if cpuType == cpuTypeAppleGPU { return false }
            return cpuType == cpuTypeARM64
        }
        return false
    }

    static func machOUUID(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let slice = locateARM64Slice(in: handle),
              let headerData = try? readHeaderAndCommands(from: handle, sliceOffset: slice.offset, sliceSize: slice.size),
              let parsed = try? parseThinMachOHeader(headerData, sliceSize: slice.size) else {
            return nil
        }
        return parsed.uuid
    }

    static func extractXMLEntitlements(at url: URL) -> Data? {
        guard let superBlob = readCodeSignatureSuperBlob(at: url) else {
            return nil
        }
        return extractSubBlob(from: superBlob, slotType: slotEntitlements, expectedMagic: csMagicEntitlements)
    }

    static func extractCMSSignature(at url: URL) -> Data? {
        guard let superBlob = readCodeSignatureSuperBlob(at: url) else {
            return nil
        }
        guard let cms = extractSubBlob(from: superBlob, slotType: slotSignature, expectedMagic: csMagicBlobWrapper),
              !cms.isEmpty else {
            return nil
        }
        return cms
    }

    static func signMachO(at url: URL, target: MachOSignTarget, identity: SigningIdentity) throws {
        let fm = FileManager.default
        let sourceHandle = try FileHandle(forReadingFrom: url)
        var sourceClosed = false
        defer {
            if !sourceClosed {
                try? sourceHandle.close()
            }
        }

        let fileSize = try sourceHandle.seekToEnd()
        guard fileSize >= 8 else {
            throw LCSelfSignerError.signingFailed("Mach-O binary '\(target.identifier)' is empty or truncated.")
        }

        let leading = try readExact(from: sourceHandle, at: 0, count: 8)
        let beMagic = readUInt32BE(leading, at: 0)
        if beMagic == fatMagic64Big {
            throw LCSelfSignerError.signingFailed("64-bit FAT Mach-O binaries are not supported.")
        }

        let parentDir = url.deletingLastPathComponent()
        let tempOutputURL = parentDir.appendingPathComponent(".lc-sign-\(UUID().uuidString).tmp")
        var tempCleanupURLs: [URL] = [tempOutputURL]
        defer {
            for tempURL in tempCleanupURLs {
                if fm.fileExists(atPath: tempURL.path) {
                    try? fm.removeItem(at: tempURL)
                }
            }
        }

        if beMagic == fatMagicBig {
            let nfat = Int(readUInt32BE(leading, at: 4))
            let fatHeaderSize = 8 + nfat * 20
            guard nfat >= 1, nfat <= 32, UInt64(fatHeaderSize) <= fileSize else {
                throw LCSelfSignerError.signingFailed("Invalid FAT Mach-O header in '\(target.identifier)'.")
            }

            let fatHeaderData = try readExact(from: sourceHandle, at: 0, count: fatHeaderSize)

            struct FatSlicePlan {
                let cpuType: UInt32
                let cpuSubtype: UInt32
                let align: UInt32
                let sourceOffset: UInt64
                let signedSliceURL: URL?
                let outputSize: UInt64
            }

            var plans: [FatSlicePlan] = []
            plans.reserveCapacity(nfat)

            for i in 0..<nfat {
                let base = 8 + i * 20
                let cpuType = readUInt32BE(fatHeaderData, at: base)
                let cpuSub = readUInt32BE(fatHeaderData, at: base + 4)
                let offset = UInt64(readUInt32BE(fatHeaderData, at: base + 8))
                let size = UInt64(readUInt32BE(fatHeaderData, at: base + 12))
                let align = max(readUInt32BE(fatHeaderData, at: base + 16), 4)
                guard offset + size <= fileSize else {
                    throw LCSelfSignerError.signingFailed("FAT slice out of bounds in '\(target.identifier)'.")
                }

                if cpuType == cpuTypeARM64 {
                    let tempSliceURL = parentDir.appendingPathComponent(".lc-slice-\(UUID().uuidString)-\(i).tmp")
                    tempCleanupURLs.append(tempSliceURL)
                    let signedSize = try signThinARM64Slice(
                        sourceHandle: sourceHandle,
                        sliceOffset: offset,
                        sliceSize: size,
                        destinationURL: tempSliceURL,
                        target: target,
                        identity: identity
                    )
                    plans.append(
                        FatSlicePlan(
                            cpuType: cpuType,
                            cpuSubtype: cpuSub,
                            align: align,
                            sourceOffset: offset,
                            signedSliceURL: tempSliceURL,
                            outputSize: signedSize
                        )
                    )
                } else {
                    plans.append(
                        FatSlicePlan(
                            cpuType: cpuType,
                            cpuSubtype: cpuSub,
                            align: align,
                            sourceOffset: offset,
                            signedSliceURL: nil,
                            outputSize: size
                        )
                    )
                }
            }

            var cursor = UInt64(fatHeaderSize)
            var outOffsets: [UInt64] = []
            outOffsets.reserveCapacity(plans.count)
            for plan in plans {
                let boundary = UInt64(1) << UInt64(min(plan.align, 16))
                cursor = (cursor + boundary - 1) & ~(boundary - 1)
                guard cursor <= UInt64(UInt32.max), plan.outputSize <= UInt64(UInt32.max) else {
                    throw LCSelfSignerError.signingFailed("FAT binary '\(target.identifier)' exceeds 4 GiB limit.")
                }
                outOffsets.append(cursor)
                cursor += plan.outputSize
            }

            guard fm.createFile(atPath: tempOutputURL.path, contents: nil) else {
                throw LCSelfSignerError.signingFailed("Could not create temporary file while signing '\(target.identifier)'.")
            }
            let outHandle = try FileHandle(forWritingTo: tempOutputURL)
            defer { try? outHandle.close() }

            var outFatHeader = Data(capacity: fatHeaderSize)
            appendUInt32BE(&outFatHeader, fatMagicBig)
            appendUInt32BE(&outFatHeader, UInt32(plans.count))
            for (plan, off) in zip(plans, outOffsets) {
                appendUInt32BE(&outFatHeader, plan.cpuType)
                appendUInt32BE(&outFatHeader, plan.cpuSubtype)
                appendUInt32BE(&outFatHeader, UInt32(off))
                appendUInt32BE(&outFatHeader, UInt32(plan.outputSize))
                appendUInt32BE(&outFatHeader, plan.align)
            }
            try outHandle.write(contentsOf: outFatHeader)

            var writtenCursor = UInt64(outFatHeader.count)
            for (plan, off) in zip(plans, outOffsets) {
                if off > writtenCursor {
                    try writeZeroPadding(to: outHandle, count: Int(off - writtenCursor))
                    writtenCursor = off
                }
                if let signedURL = plan.signedSliceURL {
                    let sliceHandle = try FileHandle(forReadingFrom: signedURL)
                    defer { try? sliceHandle.close() }
                    try copyRange(from: sliceHandle, offset: 0, length: plan.outputSize, to: outHandle)
                } else {
                    try copyRange(from: sourceHandle, offset: plan.sourceOffset, length: plan.outputSize, to: outHandle)
                }
                writtenCursor += plan.outputSize
            }
            try outHandle.close()
        } else {
            _ = try signThinARM64Slice(
                sourceHandle: sourceHandle,
                sliceOffset: 0,
                sliceSize: fileSize,
                destinationURL: tempOutputURL,
                target: target,
                identity: identity
            )
        }

        try sourceHandle.close()
        sourceClosed = true
        try replaceSignedBinaryAtomically(tempURL: tempOutputURL, targetURL: url)
    }

    static func verifySealedSlots(
        at executableURL: URL,
        expectedInfoPlist: Data,
        expectedCodeResources: Data,
        bundleLabel: String
    ) throws {
        guard let sb = readCodeSignatureSuperBlob(at: executableURL) else {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': missing LC_CODE_SIGNATURE.")
        }

        guard sb.count >= 12, readUInt32BE(sb, at: 0) == csMagicEmbeddedSignature else {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': bad SuperBlob magic.")
        }
        let count = Int(readUInt32BE(sb, at: 8))
        guard 12 + count * 8 <= sb.count else {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': truncated SuperBlob index.")
        }

        var cdData: Data?
        for i in 0..<count {
            let slotType = readUInt32BE(sb, at: 12 + i * 8)
            let offset = Int(readUInt32BE(sb, at: 16 + i * 8))
            if slotType == slotCodeDirectory, offset + 8 <= sb.count {
                let len = Int(readUInt32BE(sb, at: offset + 4))
                if len >= 8, offset + len <= sb.count {
                    cdData = sb.subdata(in: offset..<(offset + len))
                }
                break
            }
        }

        guard let cd = cdData, cd.count >= 0x58 else {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': missing CodeDirectory.")
        }

        let hashOffset = Int(readUInt32BE(cd, at: 16))
        let nSpecial = Int(readUInt32BE(cd, at: 24))

        func slotHash(_ slot: Int) -> Data? {
            guard slot >= 1, slot <= nSpecial else { return nil }
            let pos = hashOffset - slot * 32
            guard pos >= 0, pos + 32 <= cd.count else { return nil }
            return cd.subdata(in: pos..<(pos + 32))
        }

        if let infoHash = slotHash(Int(slotInfo)), infoHash != sha256(expectedInfoPlist) {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': Info.plist hash mismatch.")
        }
        if let resHash = slotHash(Int(slotResources)), resHash != sha256(expectedCodeResources) {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': CodeResources hash mismatch.")
        }
    }

    // MARK: - Low-Level Helpers

    internal static func isEntitlementTrue(_ value: Any?) -> Bool {
        guard let value else { return false }
        let obj: AnyObject = value as AnyObject
        if CFGetTypeID(obj) == CFBooleanGetTypeID() {
            return (value as? Bool) ?? false
        }
        return false
    }

    internal static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    internal static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    internal static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, at: offset))
        let hi = UInt64(readUInt32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }

    internal static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    internal static func writeUInt32LE(_ data: inout Data, _ value: UInt32, at offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
        data[offset + 2] = UInt8((value >> 16) & 0xFF)
        data[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    internal static func writeUInt64LE(_ data: inout Data, _ value: UInt64, at offset: Int) {
        writeUInt32LE(&data, UInt32(value & 0xFFFFFFFF), at: offset)
        writeUInt32LE(&data, UInt32((value >> 32) & 0xFFFFFFFF), at: offset + 4)
    }

    internal static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    internal static func appendUInt64BE(_ data: inout Data, _ value: UInt64) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
}
