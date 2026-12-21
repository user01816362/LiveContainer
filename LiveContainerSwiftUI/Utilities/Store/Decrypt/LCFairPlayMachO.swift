//  LCFairPlayMachO.swift
//  LiveContainerSwiftUI
//
//  SPDX-License-Identifier: GPL-3.0-only
//  Swift implementation derived from EthanArbuckle/fairplay-decrypt's core.py
//  and the Re13orn/IPA-Decrypt Swift port.

import Foundation

struct LCFairPlaySlice: Sendable {
    let base: Int
    let offset: Int
    let size: Int
    let cryptID: Int
    let cpu: UInt32
    let subtype: UInt32
}

struct LCMachOFile {
    let handle: FileHandle
    let count: Int

    func read(at offset: Int, length: Int) throws -> Data {
        guard offset >= 0, length >= 0, offset <= count, length <= count - offset else {
            throw LCFairPlayError.badSize
        }
        if length == 0 { return Data() }
        try handle.seek(toOffset: UInt64(offset))
        guard let bytes = try handle.read(upToCount: length), bytes.count == length else {
            throw LCFairPlayError.badSize
        }
        return bytes
    }

    func write(_ bytes: Data, at offset: Int) throws {
        guard offset >= 0, offset <= count, bytes.count <= count - offset else {
            throw LCFairPlayError.badSize
        }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: bytes)
    }

    func u32(_ offset: Int, big: Bool = false) throws -> UInt32 {
        try Data(try read(at: offset, length: 4)).lcU32(0, big: big)
    }
}

enum LCFairPlayMachO {
    private static let cpuARM: UInt32 = 0x0000000c
    private static let cpuARM64: UInt32 = 0x0100000c
    private static let cpuARM64_32: UInt32 = 0x0200000c

    static func containsEncryptedSlices(at url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard size >= 4 else { return false }
        let file = LCMachOFile(handle: handle, count: size)
        let magic = try file.u32(0, big: true)
        guard [0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca,
               0xcffaedfe, 0xcefaedfe].contains(magic) else { return false }
        do {
            return !(try slices(in: file)).isEmpty
        } catch LCFairPlayError.unsupportedMachO {
            // A valid non-ARM binary is outside the iOS decrypt target.
            return false
        }
    }

    /// Returns only slices whose `cryptid` is nonzero (i.e. still encrypted).
    static func slices(in data: LCMachOFile) throws -> [LCFairPlaySlice] {
        let magic = try data.u32(0, big: true)
        var machos = [(base: Int, length: Int, cpu: UInt32, subtype: UInt32)]()
        if [0xcafebabe, 0xcafebabf, 0xbebafeca, 0xbfbafeca].contains(magic) {
            let swapped = magic == 0xbebafeca || magic == 0xbfbafeca
            let wide = magic == 0xcafebabf || magic == 0xbfbafeca
            let count = Int(try data.u32(4, big: !swapped))
            guard (1...32).contains(count) else { throw LCFairPlayError.invalidMachO }
            let entrySize = wide ? 32 : 20
            guard count <= (data.count - 8) / entrySize else { throw LCFairPlayError.invalidMachO }
            let tableEnd = 8 + count * entrySize
            for i in 0..<count {
                let start = 8 + i * entrySize
                let cpu = try data.u32(start, big: !swapped)
                guard isSupportedARM(cpu) else { continue }
                let subtype = try data.u32(start + 4, big: !swapped)
                let offset = wide
                    ? try Data(try data.read(at: start + 8, length: 8)).lcUint(0, bytes: 8, big: !swapped)
                    : UInt64(try data.u32(start + 8, big: !swapped))
                let size = wide
                    ? try Data(try data.read(at: start + 16, length: 8)).lcUint(0, bytes: 8, big: !swapped)
                    : UInt64(try data.u32(start + 12, big: !swapped))
                guard size > 0, offset >= UInt64(tableEnd), offset <= UInt64(data.count),
                      size <= UInt64(data.count) - offset else { throw LCFairPlayError.invalidMachO }
                machos.append((Int(offset), Int(size), cpu, subtype))
            }
        } else if magic == 0xcffaedfe || magic == 0xcefaedfe {
            let cpu = try data.u32(4)
            guard isSupportedARM(cpu) else { throw LCFairPlayError.unsupportedMachO }
            machos.append((0, data.count, cpu, try data.u32(8)))
        } else {
            throw LCFairPlayError.unsupportedMachO
        }
        guard !machos.isEmpty else { throw LCFairPlayError.unsupportedMachO }
        return try machos.compactMap { base, length, expectedCPU, expectedSubtype in
            let thinMagic = try data.u32(base)
            let is64 = thinMagic == 0xfeedfacf
            guard is64 || thinMagic == 0xfeedface else { throw LCFairPlayError.invalidMachO }
            let headerSize = is64 ? 32 : 28
            guard length >= headerSize else { throw LCFairPlayError.invalidMachO }
            let cpu = try data.u32(base + 4)
            let subtype = try data.u32(base + 8)
            guard cpu == expectedCPU, subtype == expectedSubtype, isSupportedARM(cpu),
                  is64 ? cpu == cpuARM64 : (cpu == cpuARM || cpu == cpuARM64_32) else {
                throw LCFairPlayError.unsupportedMachO
            }
            let commands = Int(try data.u32(base + 16))
            let commandBytes = Int(try data.u32(base + 20))
            guard commandBytes <= length - headerSize else { throw LCFairPlayError.invalidMachO }
            let end = base + headerSize + commandBytes
            guard commands <= 1000, commands <= commandBytes / 8 else { throw LCFairPlayError.invalidMachO }
            var cursor = base + headerSize
            var found: LCFairPlaySlice?
            var seen = false
            for _ in 0..<commands {
                guard end - cursor >= 8 else { throw LCFairPlayError.invalidMachO }
                let command = try data.u32(cursor)
                let size = Int(try data.u32(cursor + 4))
                guard size >= 8, cursor + size <= end else { throw LCFairPlayError.invalidMachO }
                if command == 0x21 || command == 0x2c {
                    let minimum = command == 0x2c ? 24 : 20
                    guard command == (is64 ? 0x2c : 0x21), !seen, size >= minimum else {
                        throw LCFairPlayError.invalidMachO
                    }
                    seen = true
                    let offset = Int(try data.u32(cursor + 8))
                    let bytes = Int(try data.u32(cursor + 12))
                    let crypt = try data.u32(cursor + 16)
                    if crypt != 0 {
                        guard crypt == 1, bytes > 0, bytes % LCFairPlayCrypto.pageSize == 0,
                              offset + bytes <= length, end <= base + offset else {
                            throw LCFairPlayError.invalidEncryptionRange
                        }
                        found = LCFairPlaySlice(
                            base: base, offset: offset, size: bytes, cryptID: cursor + 16,
                            cpu: cpu, subtype: subtype
                        )
                    }
                }
                cursor += size
            }
            guard cursor == end else { throw LCFairPlayError.invalidMachO }
            return found
        }
    }

    /// Non-mutating encryption check used by the Discover UI before decrypting.
    static func encryptedSlices(at url: URL) throws -> [LCFairPlaySlice] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        return try slices(in: LCMachOFile(handle: handle, count: size))
    }

    /// Decrypt pages in place and zero each slice's `cryptid`.
    static func decrypt(
        _ file: LCMachOFile,
        slices: [LCFairPlaySlice],
        supf: Data,
        work: Data,
        onProgress: @Sendable (Double) -> Void = { _ in }
    ) throws {
        let pagesPerBatch = 64
        let totalPages = slices.reduce(0) { $0 + $1.size / LCFairPlayCrypto.pageSize }
        let progressInterval = max(1, totalPages / 100)
        var completedPages = 0
        var lastReportedPages = 0
        for slice in slices {
            let count = slice.size / LCFairPlayCrypto.pageSize
            let isSUPP = [1, 4].contains(supf.first ?? 0)
            let start = isSUPP ? 0 : try LCFairPlayCrypto.record(
                supf, pages: count, cpu: slice.cpu, subtype: slice.subtype
            )
            for first in stride(from: 0, to: count, by: pagesPerBatch) {
                try Task.checkCancellation()
                try autoreleasepool {
                    let batchCount = min(pagesPerBatch, count - first)
                    let fileOffset = slice.base + slice.offset + first * LCFairPlayCrypto.pageSize
                    var batch = try file.read(
                        at: fileOffset, length: batchCount * LCFairPlayCrypto.pageSize
                    )
                    for i in 0..<batchCount {
                        let page = (i * LCFairPlayCrypto.pageSize)..<((i + 1) * LCFairPlayCrypto.pageSize)
                        let offset = fileOffset + page.lowerBound
                        let position: Int
                        if isSUPP {
                            position = try LCFairPlayCrypto.record(
                                supf,
                                pages: count,
                                cpu: slice.cpu,
                                subtype: slice.subtype,
                                absolutePage: offset / LCFairPlayCrypto.pageSize
                            )
                        } else {
                            position = start + (first + i) * 32
                        }
                        let key = try LCFairPlayCrypto.derive(
                            supf.subdata(in: position..<(position + 16)),
                            index: offset / LCFairPlayCrypto.pageSize,
                            work: work
                        )
                        let clear = try LCFairPlayCrypto.aes(
                            batch.subdata(in: page),
                            key: key,
                            iv: supf.subdata(in: (position + 16)..<(position + 32))
                        )
                        batch.replaceSubrange(page, with: clear)
                    }
                    try file.write(batch, at: fileOffset)
                }
                completedPages += min(pagesPerBatch, count - first)
                if totalPages > 0,
                   (completedPages - lastReportedPages >= progressInterval || completedPages == totalPages) {
                    onProgress(Double(completedPages) / Double(totalPages))
                    lastReportedPages = completedPages
                }
            }
            try file.write(Data(repeating: 0, count: 4), at: slice.cryptID)
        }
    }

    private static func isSupportedARM(_ cpu: UInt32) -> Bool {
        cpu == cpuARM || cpu == cpuARM64 || cpu == cpuARM64_32
    }
}
