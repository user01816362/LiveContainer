//  FairPlayChecks.swift
//  LiveContainer Tests
//
//  Standalone Swift 6 checks for the file-based FairPlay decryptor.
//  Uses the synthetic, non-account fixtures shipped by IPA-Decrypt so no
//  real Apple Account credential is ever involved.
//
//  Compile from the repo root:
//    checkdir=$(mktemp -d)
//    swiftc -swift-version 6 \
//      LiveContainerSwiftUI/Utilities/Store/Decrypt/LCFairPlayError.swift \
//      LiveContainerSwiftUI/Utilities/Store/Decrypt/LCFairPlayCrypto.swift \
//      LiveContainerSwiftUI/Utilities/Store/Decrypt/LCFairPlayMachO.swift \
//      LiveContainerSwiftUI/Utilities/Store/Decrypt/LCStoreCredentialStore.swift \
//      Tests/Store/FairPlayChecks.swift -o "$checkdir/fairplay"
//    "$checkdir/fairplay" /path/to/IPA-Decrypt/apps/ios/Tools/Tests/Fixtures

import Foundation

// Standalone harness shim; production uses the app's Objective-C helper.
enum LCSharedUtils {
    static func teamIdentifier() -> String? { nil }
}

@main
struct FairPlayChecks {
    static func main() throws {
        guard CommandLine.arguments.count >= 2 else {
            fatalError("usage: fairplay <fixture-directory>")
        }
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let credential = try Data(contentsOf: fixture.appendingPathComponent("credential.bin"))
        let expected = try Data(contentsOf: fixture.appendingPathComponent("expected.bin"))
        let encryptedIPA = fixture.appendingPathComponent("encrypted.ipa")

        // The shipped fixture IPA is a ZIP; extract its three synthetic members.
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(
            "LCFairPlayChecks-\(UUID().uuidString)", isDirectory: true
        )
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-q", "-o", encryptedIPA.path, "-d", work.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { fatalError("FAIL: fixture extraction") }

        let app = work.appendingPathComponent("Payload/Test.app", isDirectory: true)
        let license = try Data(contentsOf: app.appendingPathComponent("SC_Info/Test.sinf"))
        let pageKeys = try Data(contentsOf: app.appendingPathComponent("SC_Info/Test.supf"))

        guard let workKey = try? LCFairPlayCrypto.unwrap(license, key: credential) else {
            fatalError("FAIL: credential did not unwrap SINF")
        }
        guard workKey.count == 16, LCFairPlayCrypto.credentialMatches(credential, license: license) else {
            fatalError("FAIL: work key or credential match")
        }
        guard (try? LCFairPlayCrypto.unwrap(license, key: Data(repeating: 0xff, count: 16))) == nil else {
            fatalError("FAIL: wrong credential accepted")
        }
        guard LCStoreCredentialTestSupport.parseRoundTrip() else {
            fatalError("FAIL: credential hex parsing")
        }

        let binary = app.appendingPathComponent("Test")
        let encryptedCopy = work.appendingPathComponent("Test-original")
        try FileManager.default.copyItem(at: binary, to: encryptedCopy)
        let handle = try FileHandle(forUpdating: binary)
        let size = (try FileManager.default.attributesOfItem(atPath: binary.path)[.size] as? NSNumber)?.intValue ?? 0
        let file = LCMachOFile(handle: handle, count: size)
        let slices = try LCFairPlayMachO.slices(in: file)
        guard slices.count == 1 else { fatalError("FAIL: expected one encrypted slice") }
        try LCFairPlayMachO.decrypt(file, slices: slices, supf: pageKeys, work: workKey)
        try handle.close()

        let clear = try Data(contentsOf: binary)
        let cryptID = slices[0].cryptID
        guard clear[cryptID..<(cryptID + 4)].allSatisfy({ $0 == 0 }) else {
            fatalError("FAIL: cryptid not cleared")
        }
        guard clear.suffix(4096) == expected else {
            fatalError("FAIL: decrypted page differs from fixture")
        }
        let pageIndex = (slices[0].base + slices[0].offset) / LCFairPlayCrypto.pageSize
        let supfRecordStart = try LCFairPlayCrypto.record(
            pageKeys,
            pages: slices[0].size / LCFairPlayCrypto.pageSize,
            cpu: slices[0].cpu,
            subtype: slices[0].subtype
        )
        let recordRange = supfRecordStart..<(supfRecordStart + 32)
        let pageRecord = pageKeys.subdata(in: recordRange)
        for version: UInt8 in [1, 4] {
            let headerSize = version == 1 ? 28 : 8
            let pageCount = pageIndex + 1
            var supp = Data([version, 0, 0, 0])
            if version == 1 { supp.append(Data(repeating: 0, count: 20)) }
            supp.append(contentsOf: UInt32(pageCount).bigEndianBytes)
            supp.append(Data(repeating: 0, count: pageCount * 32))
            supp.replaceSubrange(
                (headerSize + pageIndex * 32)..<(headerSize + (pageIndex + 1) * 32),
                with: pageRecord
            )
            let suppBinary = work.appendingPathComponent("Test-supp-\(version)")
            try FileManager.default.copyItem(at: encryptedCopy, to: suppBinary)
            let suppHandle = try FileHandle(forUpdating: suppBinary)
            let suppFile = LCMachOFile(handle: suppHandle, count: size)
            let suppSlices = try LCFairPlayMachO.slices(in: suppFile)
            try LCFairPlayMachO.decrypt(
                suppFile,
                slices: suppSlices,
                supf: supp,
                work: workKey
            )
            let clearSupp = try Data(contentsOf: suppBinary)
            guard clearSupp.suffix(4096) == expected else {
                fatalError("FAIL: SUPP v\(version) decrypted page differs from fixture")
            }
            try suppHandle.close()
        }
        print("PASS FairPlay: credential, SUPF, SUPP v1/v4, slice parse, page decrypt, cryptid")
    }
}

private extension UInt32 {
    var bigEndianBytes: [UInt8] {
        withUnsafeBytes(of: bigEndian, Array.init)
    }
}

// The Keychain store is only parsed and compiled here; Keychain access needs an iOS host.
private enum LCStoreCredentialTestSupport {
    static func parseRoundTrip() -> Bool {
        let bytes = Data((0..<16).map(UInt8.init))
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return (try? LCStoreCredentialStore.parse(hex)) == bytes
    }
}
