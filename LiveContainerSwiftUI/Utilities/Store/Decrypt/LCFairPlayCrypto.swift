//  LCFairPlayCrypto.swift
//  LiveContainerSwiftUI
//
//  SPDX-License-Identifier: GPL-3.0-only
//  Swift implementation derived from EthanArbuckle/fairplay-decrypt's core.py
//  and the Re13orn/IPA-Decrypt Swift port.
//
//  Pure file-format cryptography: no private API, no JIT, no entitlements.
//  A 16-byte per-account credential must already have been imported by the
//  user; this code never mints one and never contacts Apple.

import CommonCrypto
import CryptoKit
import Foundation

enum LCFairPlayCrypto {
    static let pageSize = 4096

    /// Verify that a credential can unwrap a given SINF without keeping the
    /// derived key. Used by the importer for immediate, non-destructive feedback.
    static func credentialMatches(_ credential: Data, license: Data) -> Bool {
        (try? unwrap(license, key: credential)) != nil
    }

    /// Locate a TLV atom inside a SINF record and return its payload range.
    static func field(_ data: Data, _ name: String, in range: Range<Int>) throws -> Range<Int> {
        var cursor = range.lowerBound
        var match: Range<Int>?
        while cursor < range.upperBound {
            let size = Int(try data.lcUint(cursor, bytes: 4, big: true))
            guard size >= 8, cursor + size <= range.upperBound else {
                throw LCFairPlayError.unsupportedLicense
            }
            if data.subdata(in: (cursor + 4)..<(cursor + 8)) == Data(name.utf8) {
                guard match == nil else { throw LCFairPlayError.unsupportedLicense }
                match = (cursor + 8)..<(cursor + size)
            }
            cursor += size
        }
        guard let match else { throw LCFairPlayError.unsupportedLicense }
        return match
    }

    /// Unwrap the per-application 16-byte work key from a SINF license.
    static func unwrap(_ sinf: Data, key: Data) throws -> Data {
        let root = try field(sinf, "sinf", in: 0..<sinf.count)
        guard root == 8..<sinf.count else { throw LCFairPlayError.unsupportedLicense }
        let schi = try field(sinf, "schi", in: root)
        let name = sinf.subdata(in: try field(sinf, "name", in: schi)).prefix { $0 != 0 }
        let iv = sinf.subdata(in: try field(sinf, "iviv", in: schi))
        var wrapped = sinf.subdata(in: try field(sinf, "priv", in: schi))
        if wrapped.count == 440, wrapped.suffix(8).allSatisfy({ $0 == 0 }) {
            wrapped.removeLast(8)
        }
        guard [432, 448].contains(wrapped.count), iv.count == 16, key.count == 16 else {
            throw LCFairPlayError.unsupportedLicense
        }
        let work = try aes(
            wrapped,
            key: Data(key.map { $0 ^ 48 }),
            iv: Data(Insecure.MD5.hash(data: Data(name) + iv))
        )
        guard work.prefix(4) == Data("itun".utf8),
              work[20..<24] == Data("key ".utf8),
              work[44..<48] == Data("iviv".utf8) else {
            throw LCFairPlayError.credentialMismatch
        }
        return work.subdata(in: 24..<40)
    }

    /// Find the start of the page-key table for a Mach-O slice inside SUPF.
    static func record(
        _ pageKeys: Data,
        pages required: Int,
        cpu: UInt32,
        subtype: UInt32,
        absolutePage: Int? = nil
    ) throws -> Int {
        if [1, 4].contains(pageKeys.first ?? 0) {
            guard let absolutePage, absolutePage >= 0 else { throw LCFairPlayError.unsupportedSUPP }
            let header = 4 + (pageKeys[0] == 1 ? 20 : 0)
            let count = Int(try pageKeys.lcUint(header, bytes: 4, big: true))
            guard (1...1_048_576).contains(count),
                  count <= (pageKeys.count - header - 4) / 32,
                  absolutePage < count else {
                throw LCFairPlayError.missingPageKeys
            }
            return header + 4 + absolutePage * 32
        }

        guard pageKeys.count >= 12, [3, 5].contains(pageKeys[0]),
              ["319", "322", "325", "328", "405", "502", "507", "510", "611", "612"]
                .contains(String(decoding: pageKeys[1..<4], as: UTF8.self)) else {
            throw LCFairPlayError.unsupportedSUPF
        }
        let header = pageKeys[0] == 3 ? 32 : 12
        let count = Int(try pageKeys.lcUint(8, bytes: 4, big: true))
        guard (1...16).contains(count) else { throw LCFairPlayError.unsupportedSUPF }
        var cursor = 12
        for _ in 0..<count {
            let length = Int(try pageKeys.lcUint(cursor, bytes: 4, big: true))
            guard length >= header, cursor + 4 + length <= pageKeys.count else {
                throw LCFairPlayError.unsupportedSUPF
            }
            let recordSubtype = try pageKeys.lcUint(cursor + 8, bytes: 4, big: true)
            if try pageKeys.lcUint(cursor + 4, bytes: 4, big: true) == UInt64(cpu),
               UInt32(truncatingIfNeeded: recordSubtype) & 0x00ff_ffff == subtype & 0x00ff_ffff {
                let pages = Int(try pageKeys.lcUint(cursor + header, bytes: 4, big: true))
                guard pages >= required, length >= header + pages * 32 else {
                    throw LCFairPlayError.missingPageKeys
                }
                return cursor + 4 + header
            }
            cursor += length + 4
        }
        throw LCFairPlayError.unsupportedSUPF
    }

    /// Derive the AES key for one 4 KB page from its 16-byte wrapped record.
    static func derive(_ wrapped: Data, index: Int, work: Data) throws -> Data {
        var shifted = (UInt64(index) << 12).bigEndian
        let page = withUnsafeBytes(of: &shifted) { Data($0) }
        let inputs = [Data(wrapped.suffix(8)) + page, wrapped, page + wrapped.prefix(8)]
        let words = try inputs.map { bytes -> [UInt64] in
            let transformed = try aes(bytes, key: work, iv: nil, encrypt: true)
            return try (0..<8).map { try transformed.lcUint($0 * 2, bytes: 2, big: true) }
        }
        let first = zip(finish(words[0]), words[1]).map(^)
        let second = zip(finish(first), words[2]).map(^)
        return Data(finish(second).flatMap { [UInt8($0 >> 8), UInt8(truncatingIfNeeded: $0)] })
    }

    /// The fixed mixing network shared by every FairPlay page-key derivation.
    static func finish(_ state: [UInt64]) -> [UInt64] {
        let selectors = [[(0, 1), (2, 3), (4, 5), (6, 7)],
                         [(2, 1), (0, 3), (4, 7), (6, 5)],
                         [(2, 0), (4, 1), (6, 3), (7, 5)],
                         [(1, 2), (4, 0), (7, 3), (5, 6)]]
        let constants: [UInt64] = [0x68547c2e, 0x7e05e1de, 0xd495038b, 0x0ab24add]
        var src = state
        for round in selectors {
            src = zip(round, constants).flatMap { pair, constant in
                let mixed = src[pair.0] + src[pair.1]
                let x = ((mixed * mixed) & 0xffffffff) ^ (mixed >> 16) ^ constant
                return [x & 0xffff, x >> 16]
            }
        }
        let finalSelectors = [[0, 1, 2, 3], [0, 2, 4, 6], [0, 3, 5, 7], [4, 5, 6, 7]]
        let finalConstants: [UInt64] = [0x5b7198c7, 0xeb5de22c, 0x0f8aa8fa, 0xf6e1bb3f]
        let dst = zip(finalSelectors, finalConstants).flatMap { q, constant in
            let a = (src[q[1]] << 16) | src[q[0]]
            let b = (src[q[3]] << 16) | src[q[2]]
            let mixed = (a + b) & 0xffffffff
            let square = mixed * mixed
            let x = (square & 0xffffffff) ^ (square >> 32) ^ constant
            return [x & 0xffff, x >> 16]
        }
        return zip(state, dst).map(^)
    }

    static func aes(_ data: Data, key: Data, iv: Data?, encrypt: Bool = false) throws -> Data {
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var written = 0
        let length = output.count
        let iv = iv ?? Data()
        let status = output.withUnsafeMutableBytes { dest in
            key.withUnsafeBytes { keyBytes in
                iv.withUnsafeBytes { ivBytes in
                    data.withUnsafeBytes { bytes in
                        CCCrypt(
                            CCOperation(encrypt ? kCCEncrypt : kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(iv.isEmpty ? kCCOptionECBMode : 0),
                            keyBytes.baseAddress, key.count,
                            ivBytes.baseAddress,
                            bytes.baseAddress, data.count,
                            dest.baseAddress, length, &written
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess, written == data.count else { throw LCFairPlayError.aesFailed }
        return output.prefix(written)
    }
}

extension Data {
    func lcUint(_ offset: Int, bytes: Int, big: Bool) throws -> UInt64 {
        guard offset >= 0, offset <= count, bytes >= 0, bytes <= count - offset else {
            throw LCFairPlayError.badSize
        }
        var number: UInt64 = 0
        for step in 0..<bytes {
            let index = startIndex + offset + (big ? step : bytes - 1 - step)
            number = (number << 8) | UInt64(self[index])
        }
        return number
    }

    func lcU32(_ offset: Int, big: Bool = false) throws -> UInt32 {
        UInt32(try lcUint(offset, bytes: 4, big: big))
    }
}
