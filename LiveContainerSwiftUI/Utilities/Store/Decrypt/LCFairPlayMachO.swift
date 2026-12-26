//  LCFairPlayMachO.swift
//  LiveContainerSwiftUI
//
//  Bounded Mach-O inspection for system FairPlay decryption.

import Foundation

struct LCFairPlaySlice: Sendable {
    let base: Int
    let length: Int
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
        guard length > 0 else { return Data() }
        try handle.seek(toOffset: UInt64(offset))
        guard let data = try handle.read(upToCount: length), data.count == length else {
            throw LCFairPlayError.badSize
        }
        return data
    }

    func uint32(at offset: Int, bigEndian: Bool = false) throws -> UInt32 {
        UInt32(try read(at: offset, length: 4).unsignedInteger(at: 0, bytes: 4, bigEndian: bigEndian))
    }

    func uint64(at offset: Int, bigEndian: Bool = false) throws -> UInt64 {
        try read(at: offset, length: 8).unsignedInteger(at: 0, bytes: 8, bigEndian: bigEndian)
    }

    func write(_ data: Data, at offset: Int) throws {
        guard offset >= 0, offset <= count, data.count <= count - offset else {
            throw LCFairPlayError.badSize
        }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
    }
}

enum LCFairPlayMachO {
    private static let cpuARM: UInt32 = 12
    private static let cpuARM64: UInt32 = 0x0100_000c
    private static let cpuARM64_32: UInt32 = 0x0200_000c
    private static let fat32BigEndian: UInt32 = 0xcafe_babe
    private static let fat64BigEndian: UInt32 = 0xcafe_babf
    private static let fat32LittleEndian: UInt32 = 0xbeba_feca
    private static let fat64LittleEndian: UInt32 = 0xbfba_feca
    private static let macho32LittleEndian: UInt32 = 0xcefa_edfe
    private static let macho64LittleEndian: UInt32 = 0xcffa_edfe
    private static let encryptionInfo: UInt32 = 0x21
    private static let encryptionInfo64: UInt32 = 0x2c

    static func isMachO(at url: URL) throws -> Bool {
        let file = try open(url)
        defer { try? file.handle.close() }
        guard file.count >= 4 else { return false }
        let magic = try file.uint32(at: 0, bigEndian: true)
        return [fat32BigEndian, fat64BigEndian, fat32LittleEndian, fat64LittleEndian,
                macho32LittleEndian, macho64LittleEndian].contains(magic)
    }

    static func containsEncryptedSlices(at url: URL) throws -> Bool {
        do {
            return try !encryptedSlices(at: url).isEmpty
        } catch LCFairPlayError.unsupportedMachO {
            return false
        }
    }

    static func encryptedSlices(at url: URL) throws -> [LCFairPlaySlice] {
        let file = try open(url)
        defer { try? file.handle.close() }
        return try slices(in: file)
    }

    static func slices(in file: LCMachOFile) throws -> [LCFairPlaySlice] {
        guard file.count >= 4 else { throw LCFairPlayError.invalidMachO }
        let magic = try file.uint32(at: 0, bigEndian: true)
        let architectures: [(base: Int, length: Int, cpu: UInt32, subtype: UInt32)]

        switch magic {
        case fat32BigEndian, fat32LittleEndian:
            architectures = try fatArchitectures(file, wide: false, littleEndian: magic == fat32LittleEndian)
        case fat64BigEndian, fat64LittleEndian:
            architectures = try fatArchitectures(file, wide: true, littleEndian: magic == fat64LittleEndian)
        case macho32LittleEndian, macho64LittleEndian:
            let header = try thinHeader(file, base: 0, limit: file.count)
            architectures = [(0, file.count, header.cpu, header.subtype)]
        default:
            throw LCFairPlayError.unsupportedMachO
        }

        let supported = architectures.filter { isSupportedCPU($0.cpu) }
        guard !supported.isEmpty else { throw LCFairPlayError.unsupportedMachO }
        var result: [LCFairPlaySlice] = []
        for architecture in supported {
            result.append(contentsOf: try encryptedSlices(
                in: file,
                base: architecture.base,
                limit: architecture.length,
                expectedCPU: architecture.cpu,
                expectedSubtype: architecture.subtype
            ))
        }
        return result
    }

    static func clearCryptID(_ file: LCMachOFile, for slice: LCFairPlaySlice) throws {
        try file.write(Data(repeating: 0, count: 4), at: slice.cryptID)
    }

    private static func open(_ url: URL) throws -> LCMachOFile {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize, size >= 0 else { throw LCFairPlayError.badSize }
        let handle = try FileHandle(forReadingFrom: url)
        return LCMachOFile(handle: handle, count: size)
    }

    private static func fatArchitectures(
        _ file: LCMachOFile,
        wide: Bool,
        littleEndian: Bool
    ) throws -> [(base: Int, length: Int, cpu: UInt32, subtype: UInt32)] {
        guard file.count >= 8 else { throw LCFairPlayError.invalidMachO }
        let bigEndian = !littleEndian
        let count = Int(try file.uint32(at: 4, bigEndian: bigEndian))
        let recordSize = wide ? 32 : 20
        guard count > 0, count <= 32, count <= (file.count - 8) / recordSize else {
            throw LCFairPlayError.invalidMachO
        }

        var result: [(Int, Int, UInt32, UInt32)] = []
        for index in 0..<count {
            let start = 8 + index * recordSize
            let cpu = try file.uint32(at: start, bigEndian: bigEndian)
            let subtype = try file.uint32(at: start + 4, bigEndian: bigEndian)
            let rawOffset = wide
                ? try file.uint64(at: start + 8, bigEndian: bigEndian)
                : UInt64(try file.uint32(at: start + 8, bigEndian: bigEndian))
            let rawLength = wide
                ? try file.uint64(at: start + 16, bigEndian: bigEndian)
                : UInt64(try file.uint32(at: start + 12, bigEndian: bigEndian))
            guard rawOffset <= UInt64(file.count), rawLength > 0,
                  rawLength <= UInt64(file.count) - rawOffset,
                  rawOffset <= UInt64(Int.max), rawLength <= UInt64(Int.max) else {
                throw LCFairPlayError.invalidMachO
            }
            result.append((Int(rawOffset), Int(rawLength), cpu, subtype))
        }
        return result
    }

    private static func thinHeader(
        _ file: LCMachOFile,
        base: Int,
        limit: Int
    ) throws -> (cpu: UInt32, subtype: UInt32, is64: Bool, headerSize: Int, commandCount: Int, commandBytes: Int) {
        guard base >= 0, limit >= 0, base <= file.count, limit <= file.count - base,
              limit >= 28 else { throw LCFairPlayError.invalidMachO }
        let magic = try file.uint32(at: base, bigEndian: true)
        let is64 = magic == macho64LittleEndian
        guard is64 || magic == macho32LittleEndian else { throw LCFairPlayError.invalidMachO }
        let headerSize = is64 ? 32 : 28
        guard limit >= headerSize else { throw LCFairPlayError.invalidMachO }
        let cpu = try file.uint32(at: base + 4)
        let subtype = try file.uint32(at: base + 8)
        let commandCount = Int(try file.uint32(at: base + 16))
        let commandBytes = Int(try file.uint32(at: base + 20))
        guard commandCount <= 1000, commandBytes <= limit - headerSize,
              commandCount <= commandBytes / 8 else { throw LCFairPlayError.invalidMachO }
        return (cpu, subtype, is64, headerSize, commandCount, commandBytes)
    }

    private static func encryptedSlices(
        in file: LCMachOFile,
        base: Int,
        limit: Int,
        expectedCPU: UInt32,
        expectedSubtype: UInt32
    ) throws -> [LCFairPlaySlice] {
        let header = try thinHeader(file, base: base, limit: limit)
        guard header.cpu == expectedCPU, header.subtype == expectedSubtype,
              isSupportedCPU(header.cpu),
              (header.is64
                ? (header.cpu == cpuARM64 || header.cpu == cpuARM64_32)
                : header.cpu == cpuARM) else {
            throw LCFairPlayError.unsupportedMachO
        }

        let commandsStart = base + header.headerSize
        let commandsEnd = commandsStart + header.commandBytes
        var cursor = commandsStart
        var sawEncryptionCommand = false
        var result: [LCFairPlaySlice] = []

        for _ in 0..<header.commandCount {
            guard cursor <= commandsEnd - 8 else { throw LCFairPlayError.invalidMachO }
            let command = try file.uint32(at: cursor)
            let commandSize = Int(try file.uint32(at: cursor + 4))
            guard commandSize >= 8, commandSize % 4 == 0,
                  commandSize <= commandsEnd - cursor else { throw LCFairPlayError.invalidMachO }

            if command == encryptionInfo || command == encryptionInfo64 {
                let expectedCommand = header.is64 ? encryptionInfo64 : encryptionInfo
                let minimumSize = header.is64 ? 24 : 20
                guard command == expectedCommand, !sawEncryptionCommand,
                      commandSize >= minimumSize else { throw LCFairPlayError.invalidMachO }
                sawEncryptionCommand = true
                let encryptionOffset = Int(try file.uint32(at: cursor + 8))
                let encryptionSize = Int(try file.uint32(at: cursor + 12))
                let cryptID = try file.uint32(at: cursor + 16)
                if cryptID != 0 {
                    guard cryptID == 1, encryptionSize > 0,
                          encryptionOffset <= limit, encryptionSize <= limit - encryptionOffset,
                          commandsEnd <= base + encryptionOffset else {
                        throw LCFairPlayError.invalidEncryptionRange
                    }
                    result.append(LCFairPlaySlice(
                        base: base,
                        length: limit,
                        offset: encryptionOffset,
                        size: encryptionSize,
                        cryptID: cursor + 16,
                        cpu: header.cpu,
                        subtype: header.subtype
                    ))
                }
            }
            cursor += commandSize
        }
        guard cursor == commandsEnd else { throw LCFairPlayError.invalidMachO }
        return result
    }

    private static func isSupportedCPU(_ cpu: UInt32) -> Bool {
        cpu == cpuARM || cpu == cpuARM64 || cpu == cpuARM64_32
    }
}

private extension Data {
    func unsignedInteger(at offset: Int, bytes: Int, bigEndian: Bool) throws -> UInt64 {
        guard offset >= 0, bytes >= 0, bytes <= 8, offset <= count, bytes <= count - offset else {
            throw LCFairPlayError.badSize
        }
        var value: UInt64 = 0
        for index in 0..<bytes {
            let sourceIndex = offset + (bigEndian ? index : bytes - index - 1)
            value = (value << 8) | UInt64(self[startIndex + sourceIndex])
        }
        return value
    }
}
