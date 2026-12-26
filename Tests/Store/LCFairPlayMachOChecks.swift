import Foundation

// Standalone-check stand-in for String.loc in Utilities/Shared.swift.
extension String {
    var loc: String { self }
    func localizeWithFormat(_ arguments: CVarArg...) -> String {
        String(format: self, arguments)
    }
}

@main
enum LCFairPlayMachOChecks {
    static func main() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LCFairPlayMachOChecks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        try checkThinMachO(in: directory)
        print("PASS thin Mach-O")
        try checkFatMachO(in: directory, wide: false)
        print("PASS FAT32 Mach-O")
        try checkFatMachO(in: directory, wide: true)
        print("PASS FAT64 Mach-O")
        try checkInvalidFatOffset(in: directory)
        checkFailureMapping()
        print("PASS Mach-O inspection: thin, FAT32, FAT64, cryptid clearing, invalid-range rejection, structured failures")
    }

    private static func checkFailureMapping() {
        let denied = LCFairPlayError.systemFairPlayRejected(systemError: EPERM, pagesRead: 0, pagesTotal: 8)
        precondition(denied.localizedMessage.contains("EPERM 0 8"))
        precondition(denied.failure().isCertain == false)
        precondition(denied.failure().advice != nil)
        precondition(LCFairPlayError.systemFairPlayNoContext.failure().isCertain == false)
        precondition(LCFairPlayError.noWritableGroup.failure().isCertain == true)
        let wrapped = LCStoreDecryptDiagnosticError(underlying: denied, detail: "entry=raw syscall 489")
        precondition(wrapped.localizedMessage == denied.localizedMessage)
        precondition(wrapped.structuredFailure.technicalDetail == "entry=raw syscall 489")
    }

    private static func checkThinMachO(in directory: URL) throws {
        let url = directory.appendingPathComponent("thin")
        try makeThinMachO().write(to: url)
        let slices = try LCFairPlayMachO.encryptedSlices(at: url)
        precondition(slices.count == 1 && slices[0].base == 0)
        precondition(slices[0].length == makeThinMachO().count)
        precondition(slices[0].offset == 0x4000 && slices[0].size == 0x4000)
        precondition(slices[0].cpu == 0x0100_000c && slices[0].cryptID == 48)

        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        try LCFairPlayMachO.clearCryptID(
            LCMachOFile(handle: handle, count: makeThinMachO().count),
            for: slices[0]
        )
        let remainingSlices = try LCFairPlayMachO.encryptedSlices(at: url)
        precondition(remainingSlices.isEmpty)
    }

    private static func checkFatMachO(in directory: URL, wide: Bool) throws {
        let url = directory.appendingPathComponent(wide ? "fat64" : "fat32")
        let thin = makeThinMachO()
        let base = 0x4000
        let recordSize = wide ? 32 : 20
        var fat = Data(repeating: 0, count: base + thin.count)
        put(wide ? UInt32(0xcafe_babf) : UInt32(0xcafe_babe), at: 0, in: &fat, bigEndian: true)
        put(UInt32(1), at: 4, in: &fat, bigEndian: true)
        put(UInt32(0x0100_000c), at: 8, in: &fat, bigEndian: true)
        put(UInt32(0), at: 12, in: &fat, bigEndian: true)
        if wide {
            put(UInt64(base), at: 16, in: &fat, bigEndian: true)
            put(UInt64(thin.count), at: 24, in: &fat, bigEndian: true)
            put(UInt32(14), at: 32, in: &fat, bigEndian: true)
        } else {
            put(UInt32(base), at: 16, in: &fat, bigEndian: true)
            put(UInt32(thin.count), at: 20, in: &fat, bigEndian: true)
            put(UInt32(14), at: 24, in: &fat, bigEndian: true)
        }
        precondition(8 + recordSize <= base)
        fat.replaceSubrange(base..<(base + thin.count), with: thin)
        try fat.write(to: url)

        let slices = try LCFairPlayMachO.encryptedSlices(at: url)
        precondition(slices.count == 1 && slices[0].base == base)
        precondition(slices[0].length == thin.count)
        precondition(slices[0].offset == 0x4000 && slices[0].size == 0x4000)
        precondition(slices[0].cryptID == base + 48)
    }

    private static func checkInvalidFatOffset(in directory: URL) throws {
        let url = directory.appendingPathComponent("invalid-fat")
        var fat = Data(repeating: 0, count: 64)
        put(UInt32(0xcafe_babe), at: 0, in: &fat, bigEndian: true)
        put(UInt32(1), at: 4, in: &fat, bigEndian: true)
        put(UInt32(0x0100_000c), at: 8, in: &fat, bigEndian: true)
        put(UInt32(0), at: 12, in: &fat, bigEndian: true)
        put(UInt32(0xffff_fff0), at: 16, in: &fat, bigEndian: true)
        put(UInt32(0x100), at: 20, in: &fat, bigEndian: true)
        put(UInt32(14), at: 24, in: &fat, bigEndian: true)
        try fat.write(to: url)

        do {
            _ = try LCFairPlayMachO.encryptedSlices(at: url)
            preconditionFailure("Invalid architecture range was accepted")
        } catch LCFairPlayError.invalidMachO { }
    }

    private static func makeThinMachO() -> Data {
        var data = Data(repeating: 0, count: 0x8000)
        put(UInt32(0xfeed_facf), at: 0, in: &data)
        put(UInt32(0x0100_000c), at: 4, in: &data)
        put(UInt32(0), at: 8, in: &data)
        put(UInt32(2), at: 12, in: &data)
        put(UInt32(1), at: 16, in: &data)
        put(UInt32(24), at: 20, in: &data)
        put(UInt32(0), at: 24, in: &data)
        put(UInt32(0), at: 28, in: &data)
        put(UInt32(0x2c), at: 32, in: &data)
        put(UInt32(24), at: 36, in: &data)
        put(UInt32(0x4000), at: 40, in: &data)
        put(UInt32(0x4000), at: 44, in: &data)
        put(UInt32(1), at: 48, in: &data)
        put(UInt32(0), at: 52, in: &data)
        return data
    }

    private static func put<T: FixedWidthInteger>(
        _ value: T,
        at offset: Int,
        in data: inout Data,
        bigEndian: Bool = false
    ) {
        let encoded = bigEndian ? value.bigEndian : value.littleEndian
        withUnsafeBytes(of: encoded) { bytes in
            data.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
        }
    }
}
