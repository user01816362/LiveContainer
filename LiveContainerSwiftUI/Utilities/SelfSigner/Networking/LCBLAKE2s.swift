//
//  LCBLAKE2s.swift
//  LiveContainerSwiftUI
//
//  RFC 7693 BLAKE2s (32-byte hash, 16-byte keyed MAC, HMAC-BLAKE2s, and
//  WireGuard KDF primitives).
//

import Foundation

// MARK: - RFC 7693 BLAKE2s (32-Byte Hash, 16-Byte Keyed MAC, HMAC-BLAKE2s & WireGuard KDF)

enum LCBLAKE2s {
    private static let iv: [UInt32] = [
        0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A,
        0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19
    ]

    private static let sigma: [[Int]] = [
        [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
        [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
        [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
        [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
        [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
        [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
        [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
        [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
        [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
        [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0]
    ]

    @inline(__always)
    private static func rotr32(_ x: UInt32, _ n: UInt32) -> UInt32 {
        (x >> n) | (x << (32 &- n))
    }

    @inline(__always)
    private static func mix(
        _ v: inout [UInt32],
        _ a: Int, _ b: Int, _ c: Int, _ d: Int,
        _ x: UInt32, _ y: UInt32
    ) {
        v[a] = v[a] &+ v[b] &+ x
        v[d] = rotr32(v[d] ^ v[a], 16)
        v[c] = v[c] &+ v[d]
        v[b] = rotr32(v[b] ^ v[c], 12)
        v[a] = v[a] &+ v[b] &+ y
        v[d] = rotr32(v[d] ^ v[a], 8)
        v[c] = v[c] &+ v[d]
        v[b] = rotr32(v[b] ^ v[c], 7)
    }

    private static func compress(
        state h: inout [UInt32],
        block: [UInt8],
        counter t: UInt64,
        isLast: Bool
    ) {
        var v = [UInt32](repeating: 0, count: 16)
        for i in 0..<8 {
            v[i] = h[i]
            v[i + 8] = iv[i]
        }
        v[12] ^= UInt32(truncatingIfNeeded: t)
        v[13] ^= UInt32(truncatingIfNeeded: t >> 32)
        if isLast {
            v[14] = ~v[14]
        }

        var m = [UInt32](repeating: 0, count: 16)
        for i in 0..<16 {
            let o = i * 4
            m[i] = UInt32(block[o])
                | (UInt32(block[o + 1]) << 8)
                | (UInt32(block[o + 2]) << 16)
                | (UInt32(block[o + 3]) << 24)
        }

        for r in 0..<10 {
            let s = sigma[r]
            mix(&v, 0, 4, 8, 12, m[s[0]], m[s[1]])
            mix(&v, 1, 5, 9, 13, m[s[2]], m[s[3]])
            mix(&v, 2, 6, 10, 14, m[s[4]], m[s[5]])
            mix(&v, 3, 7, 11, 15, m[s[6]], m[s[7]])
            mix(&v, 0, 5, 10, 15, m[s[8]], m[s[9]])
            mix(&v, 1, 6, 11, 12, m[s[10]], m[s[11]])
            mix(&v, 2, 7, 8, 13, m[s[12]], m[s[13]])
            mix(&v, 3, 4, 9, 14, m[s[14]], m[s[15]])
        }

        for i in 0..<8 {
            h[i] ^= v[i] ^ v[i + 8]
        }
    }

    static func digest(data: [UInt8], key: [UInt8] = [], outputLength: Int = 32) -> [UInt8] {
        precondition(outputLength >= 1 && outputLength <= 32)
        precondition(key.count <= 32)

        var h = iv
        h[0] ^= 0x0101_0000 ^ (UInt32(key.count) << 8) ^ UInt32(outputLength)

        var buffer = [UInt8](repeating: 0, count: 64)
        var bufferLen = 0
        var totalBytes: UInt64 = 0

        if !key.isEmpty {
            for i in 0..<key.count {
                buffer[i] = key[i]
            }
            bufferLen = 64
        }

        var offset = 0
        while offset < data.count {
            if bufferLen == 64 {
                totalBytes &+= 64
                compress(state: &h, block: buffer, counter: totalBytes, isLast: false)
                buffer = [UInt8](repeating: 0, count: 64)
                bufferLen = 0
            }
            let take = min(64 - bufferLen, data.count - offset)
            for i in 0..<take {
                buffer[bufferLen + i] = data[offset + i]
            }
            bufferLen += take
            offset += take
        }

        totalBytes &+= UInt64(bufferLen)
        if bufferLen < 64 {
            for i in bufferLen..<64 {
                buffer[i] = 0
            }
        }
        compress(state: &h, block: buffer, counter: totalBytes, isLast: true)

        var out = [UInt8](repeating: 0, count: outputLength)
        for i in 0..<outputLength {
            out[i] = UInt8(truncatingIfNeeded: h[i >> 2] >> ((i & 3) * 8))
        }
        return out
    }

    static func hash(_ parts: [[UInt8]]) -> [UInt8] {
        var combined: [UInt8] = []
        combined.reserveCapacity(parts.reduce(0) { $0 + $1.count })
        for part in parts {
            combined.append(contentsOf: part)
        }
        return digest(data: combined, key: [], outputLength: 32)
    }

    static func mac16(key: [UInt8], data: [UInt8]) -> [UInt8] {
        digest(data: data, key: key, outputLength: 16)
    }

    static func hmac(key: [UInt8], parts: [[UInt8]]) -> [UInt8] {
        var blockKey = [UInt8](repeating: 0, count: 64)
        let normalizedKey = key.count > 64 ? digest(data: key, outputLength: 32) : key
        for i in 0..<normalizedKey.count {
            blockKey[i] = normalizedKey[i]
        }

        var ipad = [UInt8](repeating: 0x36, count: 64)
        var opad = [UInt8](repeating: 0x5C, count: 64)
        for i in 0..<64 {
            ipad[i] ^= blockKey[i]
            opad[i] ^= blockKey[i]
        }

        var innerInput = ipad
        for part in parts {
            innerInput.append(contentsOf: part)
        }
        let innerHash = digest(data: innerInput, outputLength: 32)

        var outerInput = opad
        outerInput.append(contentsOf: innerHash)
        return digest(data: outerInput, outputLength: 32)
    }

    static func kdf1(key: [UInt8], input: [UInt8]) -> [UInt8] {
        let t0 = hmac(key: key, parts: [input])
        return hmac(key: t0, parts: [[0x01]])
    }

    static func kdf2(key: [UInt8], input: [UInt8]) -> ([UInt8], [UInt8]) {
        let t0 = hmac(key: key, parts: [input])
        let t1 = hmac(key: t0, parts: [[0x01]])
        let t2 = hmac(key: t0, parts: [t1, [0x02]])
        return (t1, t2)
    }

    static func kdf3(key: [UInt8], input: [UInt8]) -> ([UInt8], [UInt8], [UInt8]) {
        let t0 = hmac(key: key, parts: [input])
        let t1 = hmac(key: t0, parts: [[0x01]])
        let t2 = hmac(key: t0, parts: [t1, [0x02]])
        let t3 = hmac(key: t0, parts: [t2, [0x03]])
        return (t1, t2, t3)
    }
}
