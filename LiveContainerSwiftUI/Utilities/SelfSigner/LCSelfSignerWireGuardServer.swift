//
//  LCSelfSignerWireGuardServer.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift WireGuard Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s loopback reflector
//  on UDP 127.0.0.1:51820, plus loopback verification and network diagnostics.
//

import CryptoKit
import Darwin
import Foundation

// MARK: - RFC 7693 BLAKE2s (32-Byte Hash, 16-Byte Keyed MAC, HMAC-BLAKE2s & WireGuard KDF)

private enum LCBLAKE2s {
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

// MARK: - WireGuard Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s State Machine

private final class LCWireGuardNoiseEngine {
    private static let construction = Array("Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s".utf8)
    private static let identifier = Array("WireGuard v1 zx2c4 Jason@zx2c4.com".utf8)
    private static let labelMac1 = Array("mac1----".utf8)
    private static let psk = [UInt8](repeating: 0, count: 32)

    private static let typeInitiation: UInt8 = 1
    private static let typeResponse: UInt8 = 2
    private static let typeData: UInt8 = 4

    private static let tai64Base: UInt64 = 0x4000_0000_0000_000A
    private static let maxActiveSessions = 16
    private static let sessionLifetimeSeconds: TimeInterval = 300.0
    private static let initiateRateLimitSeconds: TimeInterval = 2.0

    private static let c0: [UInt8] = LCBLAKE2s.hash([construction])
    private static let h0: [UInt8] = LCBLAKE2s.hash([c0, identifier])

    private struct Session {
        let peerIndex: UInt32
        let sendKey: SymmetricKey
        let recvKey: SymmetricKey
        var sendCounter: UInt64
        let createdUptime: TimeInterval
    }

    private struct PendingInitiation {
        let localIndex: UInt32
        let ck: [UInt8]
        let h: [UInt8]
        let ephemeral: Curve25519.KeyAgreement.PrivateKey
        let sentUptime: TimeInterval
    }

    private let serverPrivate: Curve25519.KeyAgreement.PrivateKey
    private let serverPublic: [UInt8]
    private let clientPublic: [UInt8]
    private let staticDH: [UInt8]
    private let mac1InKey: [UInt8]
    private let mac1OutKey: [UInt8]
    private let hAsResponder: [UInt8]
    private let hAsInitiator: [UInt8]

    private var sessions: [UInt32: Session] = [:]
    private var pending: PendingInitiation?
    private var lastTimestamp = [UInt8](repeating: 0, count: 12)
    private(set) var reflectedPackets: UInt64 = 0

    init(serverPrivateKeyBase64: String, clientPublicKeyBase64: String) {
        let privBytes = Data(base64Encoded: serverPrivateKeyBase64) ?? Data(repeating: 0, count: 32)
        let peerBytes = Data(base64Encoded: clientPublicKeyBase64) ?? Data(repeating: 0, count: 32)

        guard let privateKey = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privBytes),
              let peerPublicKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerBytes) else {
            fatalError("Invalid built-in WireGuard loopback key material")
        }

        self.serverPrivate = privateKey
        let pub = Array(privateKey.publicKey.rawRepresentation)
        let peer = Array(peerPublicKey.rawRepresentation)
        self.serverPublic = pub
        self.clientPublic = peer
        self.staticDH = Self.dh(privateKey: privateKey, publicBytes: peer) ?? [UInt8](repeating: 0, count: 32)
        self.mac1InKey = LCBLAKE2s.hash([Self.labelMac1, pub])
        self.mac1OutKey = LCBLAKE2s.hash([Self.labelMac1, peer])
        self.hAsResponder = LCBLAKE2s.hash([Self.h0, pub])
        self.hAsInitiator = LCBLAKE2s.hash([Self.h0, peer])
    }

    func handlePacket(_ packet: [UInt8]) -> [UInt8]? {
        guard packet.count >= 4,
              packet[1] == 0,
              packet[2] == 0,
              packet[3] == 0 else {
            return nil
        }

        switch (packet[0], packet.count) {
        case (Self.typeData, _):
            return handleData(packet)
        case (Self.typeInitiation, 148):
            return handleInitiation(packet)
        case (Self.typeResponse, 92):
            return handleResponse(packet)
        default:
            return nil
        }
    }

    // MARK: - Responder (Type 1 -> Type 2)

    private func handleInitiation(_ m: [UInt8]) -> [UInt8]? {
        let expectedMac1 = LCBLAKE2s.mac16(key: mac1InKey, data: Array(m[0..<116]))
        guard constantTimeEqual(expectedMac1, Array(m[116..<132])) else {
            return nil
        }

        let senderBytes = Array(m[4..<8])
        let eI = Array(m[8..<40])
        let encStatic = Array(m[40..<88])
        let encTimestamp = Array(m[88..<116])

        var ck = LCBLAKE2s.kdf1(key: Self.c0, input: eI)
        var h = LCBLAKE2s.hash([hAsResponder, eI])

        guard let dhES = Self.dh(privateKey: serverPrivate, publicBytes: eI) else { return nil }
        var k: [UInt8]
        (ck, k) = LCBLAKE2s.kdf2(key: ck, input: dhES)

        guard let sI = Self.aeadOpen(keyBytes: k, counter: 0, sealed: encStatic, aad: h),
              constantTimeEqual(sI, clientPublic) else {
            return nil
        }
        h = LCBLAKE2s.hash([h, encStatic])

        (ck, k) = LCBLAKE2s.kdf2(key: ck, input: staticDH)
        guard let stamp = Self.aeadOpen(keyBytes: k, counter: 0, sealed: encTimestamp, aad: h),
              stamp.count == 12 else {
            return nil
        }
        guard isLexicographicallyGreater(stamp, lastTimestamp) else {
            return nil
        }
        lastTimestamp = stamp
        h = LCBLAKE2s.hash([h, encTimestamp])

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let eR = Array(ephemeral.publicKey.rawRepresentation)

        ck = LCBLAKE2s.kdf1(key: ck, input: eR)
        h = LCBLAKE2s.hash([h, eR])

        guard let dhEE = Self.dh(privateKey: ephemeral, publicBytes: eI),
              let dhSE = Self.dh(privateKey: ephemeral, publicBytes: sI) else {
            return nil
        }
        ck = LCBLAKE2s.kdf1(key: ck, input: dhEE)
        ck = LCBLAKE2s.kdf1(key: ck, input: dhSE)

        let tau: [UInt8]
        (ck, tau, k) = LCBLAKE2s.kdf3(key: ck, input: Self.psk)
        h = LCBLAKE2s.hash([h, tau])

        guard let emptySealed = Self.aeadSeal(keyBytes: k, counter: 0, plaintext: [], aad: h) else {
            return nil
        }

        let localIndex = allocateLocalIndex()
        let peerIndex = readUInt32LE(senderBytes, at: 0)

        var msg: [UInt8] = [Self.typeResponse, 0, 0, 0]
        msg.reserveCapacity(92)
        appendUInt32LE(&msg, localIndex)
        msg.append(contentsOf: senderBytes)
        msg.append(contentsOf: eR)
        msg.append(contentsOf: emptySealed)

        let (tRecv, tSend) = LCBLAKE2s.kdf2(key: ck, input: [])
        storeSession(
            localIndex: localIndex,
            session: Session(
                peerIndex: peerIndex,
                sendKey: SymmetricKey(data: tSend),
                recvKey: SymmetricKey(data: tRecv),
                sendCounter: 0,
                createdUptime: ProcessInfo.processInfo.systemUptime
            )
        )
        return appendMacs(msg)
    }

    // MARK: - Active Initiator (Unknown Type 4 -> Type 1 -> Type 2 -> Keepalive)

    private func initiateHandshake() -> [UInt8]? {
        let now = ProcessInfo.processInfo.systemUptime
        if let pending, now - pending.sentUptime < Self.initiateRateLimitSeconds {
            return nil
        }

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let eI = Array(ephemeral.publicKey.rawRepresentation)

        var ck = LCBLAKE2s.kdf1(key: Self.c0, input: eI)
        var h = LCBLAKE2s.hash([hAsInitiator, eI])

        guard let dhES = Self.dh(privateKey: ephemeral, publicBytes: clientPublic) else { return nil }
        var k: [UInt8]
        (ck, k) = LCBLAKE2s.kdf2(key: ck, input: dhES)

        guard let sealedStatic = Self.aeadSeal(keyBytes: k, counter: 0, plaintext: serverPublic, aad: h) else {
            return nil
        }
        h = LCBLAKE2s.hash([h, sealedStatic])

        (ck, k) = LCBLAKE2s.kdf2(key: ck, input: staticDH)
        guard let sealedTimestamp = Self.aeadSeal(keyBytes: k, counter: 0, plaintext: Self.tai64n(), aad: h) else {
            return nil
        }
        h = LCBLAKE2s.hash([h, sealedTimestamp])

        let localIndex = allocateLocalIndex()
        var msg: [UInt8] = [Self.typeInitiation, 0, 0, 0]
        msg.reserveCapacity(148)
        appendUInt32LE(&msg, localIndex)
        msg.append(contentsOf: eI)
        msg.append(contentsOf: sealedStatic)
        msg.append(contentsOf: sealedTimestamp)

        pending = PendingInitiation(
            localIndex: localIndex,
            ck: ck,
            h: h,
            ephemeral: ephemeral,
            sentUptime: now
        )
        return appendMacs(msg)
    }

    private func handleResponse(_ m: [UInt8]) -> [UInt8]? {
        guard let pending else { return nil }
        let receiverIndex = readUInt32LE(m, at: 8)
        guard receiverIndex == pending.localIndex else { return nil }

        let expectedMac1 = LCBLAKE2s.mac16(key: mac1InKey, data: Array(m[0..<60]))
        guard constantTimeEqual(expectedMac1, Array(m[60..<76])) else {
            return nil
        }

        let peerIndex = readUInt32LE(m, at: 4)
        let eR = Array(m[12..<44])
        let encEmpty = Array(m[44..<60])

        var ck = LCBLAKE2s.kdf1(key: pending.ck, input: eR)
        var h = LCBLAKE2s.hash([pending.h, eR])

        guard let dhEE = Self.dh(privateKey: pending.ephemeral, publicBytes: eR),
              let dhSE = Self.dh(privateKey: serverPrivate, publicBytes: eR) else {
            return nil
        }
        ck = LCBLAKE2s.kdf1(key: ck, input: dhEE)
        ck = LCBLAKE2s.kdf1(key: ck, input: dhSE)

        let tau: [UInt8]
        let k: [UInt8]
        (ck, tau, k) = LCBLAKE2s.kdf3(key: ck, input: Self.psk)
        h = LCBLAKE2s.hash([h, tau])

        guard Self.aeadOpen(keyBytes: k, counter: 0, sealed: encEmpty, aad: h) != nil else {
            return nil
        }

        self.pending = nil
        let (tSend, tRecv) = LCBLAKE2s.kdf2(key: ck, input: [])
        var session = Session(
            peerIndex: peerIndex,
            sendKey: SymmetricKey(data: tSend),
            recvKey: SymmetricKey(data: tRecv),
            sendCounter: 0,
            createdUptime: ProcessInfo.processInfo.systemUptime
        )

        guard let keepalive = sealTransportPacket(session: &session, plaintext: []) else {
            return nil
        }
        storeSession(localIndex: pending.localIndex, session: session)
        return keepalive
    }

    // MARK: - Transport Data (Type 4 -> Reflect IPv4 Src/Dst)

    private func handleData(_ m: [UInt8]) -> [UInt8]? {
        guard m.count >= 32 else { return nil }
        let localIndex = readUInt32LE(m, at: 4)
        guard var session = sessions[localIndex] else {
            return initiateHandshake()
        }

        let counter = readUInt64LE(m, at: 8)
        let sealedPayload = Array(m[16...])
        guard var plain = Self.aeadOpen(key: session.recvKey, counter: counter, sealed: sealedPayload, aad: []) else {
            return nil
        }

        // Drop keepalives (empty payload) and non-IPv4 packets (e.g. IPv6).
        guard plain.count >= 20, (plain[0] >> 4) == 4 else {
            return nil
        }

        // Swap IPv4 source (12..<16) and destination (16..<20) in place;
        // IPv4/TCP/UDP checksums remain invariant under address swap.
        for i in 0..<4 {
            let tmp = plain[12 + i]
            plain[12 + i] = plain[16 + i]
            plain[16 + i] = tmp
        }

        reflectedPackets &+= 1
        guard let reply = sealTransportPacket(session: &session, plaintext: plain) else {
            return nil
        }
        sessions[localIndex] = session
        return reply
    }

    // MARK: - Helpers

    private func sealTransportPacket(session: inout Session, plaintext: [UInt8]) -> [UInt8]? {
        let counter = session.sendCounter
        session.sendCounter &+= 1
        guard let sealed = Self.aeadSeal(key: session.sendKey, counter: counter, plaintext: plaintext, aad: []) else {
            return nil
        }
        var out: [UInt8] = [Self.typeData, 0, 0, 0]
        out.reserveCapacity(16 + sealed.count)
        appendUInt32LE(&out, session.peerIndex)
        appendUInt64LE(&out, counter)
        out.append(contentsOf: sealed)
        return out
    }

    private func storeSession(localIndex: UInt32, session: Session) {
        let now = ProcessInfo.processInfo.systemUptime
        sessions = sessions.filter { now - $0.value.createdUptime <= Self.sessionLifetimeSeconds }
        while sessions.count >= Self.maxActiveSessions {
            guard let oldestKey = sessions.min(by: { $0.value.createdUptime < $1.value.createdUptime })?.key else {
                break
            }
            sessions.removeValue(forKey: oldestKey)
        }
        sessions[localIndex] = session
    }

    private func allocateLocalIndex() -> UInt32 {
        while true {
            let candidate = UInt32.random(in: 1...UInt32.max)
            if sessions[candidate] == nil && pending?.localIndex != candidate {
                return candidate
            }
        }
    }

    private func appendMacs(_ body: [UInt8]) -> [UInt8] {
        var msg = body
        msg.append(contentsOf: LCBLAKE2s.mac16(key: mac1OutKey, data: body))
        msg.append(contentsOf: repeatElement(UInt8(0), count: 16))
        return msg
    }

    private static func dh(privateKey: Curve25519.KeyAgreement.PrivateKey, publicBytes: [UInt8]) -> [UInt8]? {
        guard publicBytes.count == 32,
              let pub = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicBytes),
              let shared = try? privateKey.sharedSecretFromKeyAgreement(with: pub) else {
            return nil
        }
        return shared.withUnsafeBytes { Array($0) }
    }

    private static func wireGuardNonce(_ counter: UInt64) -> ChaChaPoly.Nonce? {
        var bytes = [UInt8](repeating: 0, count: 12)
        var le = counter.littleEndian
        withUnsafeBytes(of: &le) { raw in
            for i in 0..<8 {
                bytes[4 + i] = raw[i]
            }
        }
        return try? ChaChaPoly.Nonce(data: bytes)
    }

    private static func aeadSeal(keyBytes: [UInt8], counter: UInt64, plaintext: [UInt8], aad: [UInt8]) -> [UInt8]? {
        aeadSeal(key: SymmetricKey(data: keyBytes), counter: counter, plaintext: plaintext, aad: aad)
    }

    private static func aeadSeal(key: SymmetricKey, counter: UInt64, plaintext: [UInt8], aad: [UInt8]) -> [UInt8]? {
        guard let nonce = wireGuardNonce(counter),
              let sealed = try? ChaChaPoly.seal(plaintext, using: key, nonce: nonce, authenticating: aad) else {
            return nil
        }
        var out = Array(sealed.ciphertext)
        out.append(contentsOf: sealed.tag)
        return out
    }

    private static func aeadOpen(keyBytes: [UInt8], counter: UInt64, sealed: [UInt8], aad: [UInt8]) -> [UInt8]? {
        aeadOpen(key: SymmetricKey(data: keyBytes), counter: counter, sealed: sealed, aad: aad)
    }

    private static func aeadOpen(key: SymmetricKey, counter: UInt64, sealed: [UInt8], aad: [UInt8]) -> [UInt8]? {
        guard sealed.count >= 16,
              let nonce = wireGuardNonce(counter) else {
            return nil
        }
        let ctCount = sealed.count - 16
        let ct = sealed[0..<ctCount]
        let tag = sealed[ctCount..<sealed.count]
        guard let box = try? ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
              let opened = try? ChaChaPoly.open(box, using: key, authenticating: aad) else {
            return nil
        }
        return Array(opened)
    }

    private static func tai64n() -> [UInt8] {
        var ts = timespec()
        clock_gettime(CLOCK_REALTIME, &ts)
        let sec = tai64Base &+ UInt64(max(0, ts.tv_sec))
        let nsec = UInt32(max(0, ts.tv_nsec))
        var out = [UInt8](repeating: 0, count: 12)
        var secBE = sec.bigEndian
        var nsecBE = nsec.bigEndian
        withUnsafeBytes(of: &secBE) { raw in
            for i in 0..<8 { out[i] = raw[i] }
        }
        withUnsafeBytes(of: &nsecBE) { raw in
            for i in 0..<4 { out[8 + i] = raw[i] }
        }
        return out
    }

    private func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    private func isLexicographicallyGreater(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        for i in 0..<a.count {
            if a[i] != b[i] {
                return a[i] > b[i]
            }
        }
        return false
    }

    private func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private func readUInt64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for i in 0..<8 {
            value |= UInt64(bytes[offset + i]) << (i * 8)
        }
        return value
    }

    private func appendUInt32LE(_ target: inout [UInt8], _ value: UInt32) {
        target.append(UInt8(truncatingIfNeeded: value))
        target.append(UInt8(truncatingIfNeeded: value >> 8))
        target.append(UInt8(truncatingIfNeeded: value >> 16))
        target.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    private func appendUInt64LE(_ target: inout [UInt8], _ value: UInt64) {
        for i in 0..<8 {
            target.append(UInt8(truncatingIfNeeded: value >> (i * 8)))
        }
    }
}

// MARK: - Loopback WireGuard UDP Server & Network Diagnostics

final class LCSelfSignerWireGuardServer: @unchecked Sendable {
    static let shared = LCSelfSignerWireGuardServer()

    static let listenHost = "127.0.0.1"
    static let listenPort: UInt16 = 51820
    static let loopbackTargetIP = "10.7.0.1"
    static let wireGuardLocalIP = "10.7.0.10"

    private static let serverPrivateKeyBase64 = "UI+sCDEketXDq6vOAidLe0mYiHogMh1TA2zg3CqlxEA="
    private static let clientPublicKeyBase64 = "ow01dGyrgRSrjln9bGb6fx0FwY5XKSVMTaoKQ2GDSkM="
    private static let defaultRouteProbeIP = "203.0.113.1"

    static let loopbackConfigText: String = """
    [Interface]
    PrivateKey = AIIeeUDvk3NeAFJ9BWCQvPJize/9WZibMnGJ/0rt5k4=
    Address = 10.7.0.10/24

    [Peer]
    PublicKey = kHDoekeYhBvfW9a9UQ+UCmpbG423eejTjcjW+DT+JF0=
    AllowedIPs = 10.7.0.1/32
    Endpoint = 127.0.0.1:51820
    """

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.kdt.livecontainer.selfsigner.wireguard", qos: .userInitiated)
    private let probeQueue = DispatchQueue(label: "com.kdt.livecontainer.selfsigner.loopback-probe", qos: .utility)

    private var socketFD: Int32 = -1
    private var generation: UInt64 = 0
    private var _isRunning = false
    private var _isPortOccupiedByOtherApp = false
    private var _reflectedPacketCount: UInt64 = 0

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning
    }

    var isPortOccupiedByOtherApp: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isPortOccupiedByOtherApp
    }

    var reflectedPacketCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _reflectedPacketCount
    }

    private init() {}

    deinit {
        stop()
    }

    // MARK: - Lifecycle

    /// Starts the WireGuard loopback reflector on UDP `127.0.0.1:51820`.
    /// Automatically restarts if iOS reclaimed the underlying socket after background suspension.
    @discardableResult
    func start() -> Bool {
        lock.lock()
        if _isRunning && socketFD >= 0 && Self.isSocketAlive(socketFD) {
            lock.unlock()
            return true
        }
        // Clean up any reclaimed or stale socket before binding anew.
        if socketFD >= 0 {
            Darwin.close(socketFD)
            socketFD = -1
            _isRunning = false
        }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else {
            _isPortOccupiedByOtherApp = false
            lock.unlock()
            return false
        }

        var reuseAddr: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuseAddr, socklen_t(MemoryLayout<Int32>.size))

        var bufSize: Int32 = 4 << 20
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: 0, tv_usec: 200_000)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = Self.listenPort.bigEndian
        _ = Self.listenHost.withCString { Darwin.inet_pton(AF_INET, $0, &addr.sin_addr) }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if bindResult != 0 {
            let err = errno
            Darwin.close(fd)
            _isRunning = false
            _isPortOccupiedByOtherApp = (err == EADDRINUSE)
            lock.unlock()
            return false
        }

        generation &+= 1
        let activeGeneration = generation
        socketFD = fd
        _isRunning = true
        _isPortOccupiedByOtherApp = false
        lock.unlock()

        ioQueue.async { [weak self] in
            self?.runPacketLoop(fd: fd, expectedGeneration: activeGeneration)
        }
        return true
    }

    func stop() {
        lock.lock()
        generation &+= 1
        let fd = socketFD
        socketFD = -1
        _isRunning = false
        lock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    /// Releases `127.0.0.1:51820` when entering background without an active signing/pairing/location session.
    func stopIfIdle(hasActiveSession: Bool) {
        guard !hasActiveSession else { return }
        stop()
    }

    func exportLoopbackConfigFile() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Loopback", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent("Loopback.conf")
        try Self.loopbackConfigText.write(to: fileURL, atomically: true, encoding: .utf8)
        return fileURL
    }

    // MARK: - Loopback Probe & Diagnostics

    static func ensureLoopbackReady(timeout: TimeInterval = 3.0) async throws {
        let server = LCSelfSignerWireGuardServer.shared
        let netState = server.currentNetworkState()
        if netState.isCellularOnly && !netState.isOnWiFi {
            throw LCSelfSignerError.cellularOnlyNeedsWiFi
        }

        let initialProbe = await server.probeLoopback(timeout: timeout)
        if initialProbe.active {
            return
        }

        let started = server.start()
        if !started {
            let recheck = await server.probeLoopback(timeout: min(timeout, 2.0))
            if recheck.active {
                return
            }
            if server.isPortOccupiedByOtherApp {
                throw LCSelfSignerError.wireGuardPortInUse
            }
            throw LCSelfSignerError.loopbackUnavailable("Unable to start the local WireGuard loopback reflector.")
        }

        let postStartProbe = await server.probeLoopback(timeout: timeout)
        guard postStartProbe.active else {
            throw LCSelfSignerError.loopbackUnavailable("Loopback tunnel did not answer probe after starting WireGuard reflector.")
        }
    }

    func probeLoopback(timeout: TimeInterval = 3.0) async -> (active: Bool, backend: LCLoopbackBackend) {
        if !isRunning {
            _ = start()
        }
        let packetsBefore = reflectedPacketCount

        return await withCheckedContinuation { continuation in
            probeQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: (false, .none))
                    return
                }
                let tcpReflected = Self.performTCPLoopbackProbe(
                    targetIP: Self.loopbackTargetIP,
                    timeout: max(0.3, timeout)
                )
                guard tcpReflected else {
                    continuation.resume(returning: (false, .none))
                    return
                }

                let packetsAfter = self.reflectedPacketCount
                if packetsAfter > packetsBefore {
                    continuation.resume(returning: (true, .wireGuardReflector))
                    return
                }

                let detected = Self.classifyLoopbackRouteBackend(targetIP: Self.loopbackTargetIP)
                if detected != .none {
                    continuation.resume(returning: (true, detected))
                } else {
                    continuation.resume(returning: (true, self.isRunning ? .wireGuardReflector : .localDevVPN))
                }
            }
        }
    }

    func currentNetworkState() -> (isOnWiFi: Bool, isCellularOnly: Bool, developerModeEnabled: Bool?) {
        var isOnWiFi = false
        var hasCellular = false

        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        if Darwin.getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr {
            defer { Darwin.freeifaddrs(first) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = first
            while let current = cursor {
                defer { cursor = current.pointee.ifa_next }
                let flags = Int32(current.pointee.ifa_flags)
                guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
                guard let namePtr = current.pointee.ifa_name,
                      let addrPtr = current.pointee.ifa_addr else {
                    continue
                }
                let name = String(cString: namePtr)
                let family = Int32(addrPtr.pointee.sa_family)

                if name.hasPrefix("en"), family == AF_INET {
                    let ip = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                    }
                    // Exclude 0.0.0.0 and link-local 169.254.0.0/16.
                    if ip != 0 && (ip >> 16) != 0xA9FE {
                        isOnWiFi = true
                    }
                } else if name.hasPrefix("pdp_ip") {
                    if family == AF_INET {
                        let ip = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                            UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
                        }
                        if ip != 0 && (ip >> 16) != 0xA9FE {
                            hasCellular = true
                        }
                    } else if family == AF_INET6 {
                        let addr6 = addrPtr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                            $0.pointee.sin6_addr
                        }
                        if Self.isGlobalIPv6(addr6) {
                            hasCellular = true
                        }
                    }
                }
            }
        }

        let isCellularOnly = hasCellular && !isOnWiFi
        let developerModeEnabled = Self.queryDeveloperModeStatus()
        return (isOnWiFi, isCellularOnly, developerModeEnabled)
    }

    // MARK: - UDP Packet Loop

    private func runPacketLoop(fd: Int32, expectedGeneration: UInt64) {
        let engine = LCWireGuardNoiseEngine(
            serverPrivateKeyBase64: Self.serverPrivateKeyBase64,
            clientPublicKeyBase64: Self.clientPublicKeyBase64
        )
        var buffer = [UInt8](repeating: 0, count: 65_536)

        while true {
            guard isGenerationActive(expectedGeneration) else { break }

            var senderAddr = sockaddr_storage()
            var senderLen = socklen_t(MemoryLayout<sockaddr_storage>.size)

            let received = buffer.withUnsafeMutableBytes { rawBuf -> ssize_t in
                guard let base = rawBuf.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &senderAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.recvfrom(fd, base, rawBuf.count, 0, sockPtr, &senderLen)
                    }
                }
            }

            if received < 0 {
                let err = errno
                if err == EAGAIN || err == EWOULDBLOCK || err == EINTR {
                    continue
                }
                // Socket closed or reclaimed by OS.
                break
            }

            guard received > 0 else { continue }
            let incoming = Array(buffer[0..<received])
            guard let response = engine.handlePacket(incoming) else { continue }

            let countSnapshot = engine.reflectedPackets
            lock.lock()
            _reflectedPacketCount = countSnapshot
            lock.unlock()

            _ = response.withUnsafeBytes { rawResp -> ssize_t in
                guard let base = rawResp.baseAddress else { return -1 }
                return withUnsafePointer(to: &senderAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        Darwin.sendto(fd, base, rawResp.count, 0, sockPtr, senderLen)
                    }
                }
            }
        }

        lock.lock()
        if generation == expectedGeneration {
            _isRunning = false
            if socketFD == fd {
                Darwin.close(fd)
                socketFD = -1
            }
        }
        lock.unlock()
    }

    private func isGenerationActive(_ expectedGeneration: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return _isRunning && generation == expectedGeneration
    }

    private static func isSocketAlive(_ fd: Int32) -> Bool {
        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        return rc == 0 && UInt16(bigEndian: local.sin_port) == listenPort
    }

    // MARK: - Ephemeral TCP Loopback Reflection Probe

    private static func performTCPLoopbackProbe(targetIP: String, timeout: TimeInterval) -> Bool {
        let listenerFD = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard listenerFD >= 0 else { return false }
        defer { Darwin.close(listenerFD) }

        var reuse: Int32 = 1
        _ = Darwin.setsockopt(listenerFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        _ = setNonBlocking(listenerFD)

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_addr.s_addr = INADDR_ANY.bigEndian
        bindAddr.sin_port = 0

        let bound = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenerFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(listenerFD, 4) == 0 else { return false }

        var actualAddr = sockaddr_in()
        var actualLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gotName = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(listenerFD, $0, &actualLen)
            }
        }
        guard gotName == 0 else { return false }
        let listenerPort = UInt16(bigEndian: actualAddr.sin_port)
        guard listenerPort != 0 else { return false }

        let now = ProcessInfo.processInfo.systemUptime
        let overallDeadline = now + max(0.3, timeout)
        let firstAttemptBudget = min(1.4, max(0.3, timeout * 0.5))
        let firstDeadline = min(overallDeadline, now + firstAttemptBudget)

        if attemptTCPLoopbackConnect(
            listenerFD: listenerFD,
            listenerPort: listenerPort,
            targetIP: targetIP,
            deadline: firstDeadline
        ) {
            return true
        }

        // On cold launch, the first SYN may trigger an active WireGuard re-handshake and be dropped
        // while Darwin waits for its 1.0s SYN RTO. Pause briefly and retry once within budget.
        let remainingAfterFirst = overallDeadline - ProcessInfo.processInfo.systemUptime
        guard remainingAfterFirst > 0.25 else {
            return false
        }

        let retryDelay = min(0.6, max(0.05, remainingAfterFirst - 0.2))
        Darwin.usleep(useconds_t(retryDelay * 1_000_000))

        guard ProcessInfo.processInfo.systemUptime < overallDeadline else {
            return false
        }

        return attemptTCPLoopbackConnect(
            listenerFD: listenerFD,
            listenerPort: listenerPort,
            targetIP: targetIP,
            deadline: overallDeadline
        )
    }

    private static func attemptTCPLoopbackConnect(
        listenerFD: Int32,
        listenerPort: UInt16,
        targetIP: String,
        deadline: TimeInterval
    ) -> Bool {
        let clientFD = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard clientFD >= 0 else { return false }
        defer { Darwin.close(clientFD) }
        _ = setNonBlocking(clientFD)

        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = listenerPort.bigEndian
        guard targetIP.withCString({ Darwin.inet_pton(AF_INET, $0, &remote.sin_addr) }) == 1 else {
            return false
        }

        let connectRC = withUnsafePointer(to: &remote) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(clientFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if connectRC != 0 && errno != EINPROGRESS {
            return false
        }

        var clientConnected = (connectRC == 0)

        while ProcessInfo.processInfo.systemUptime < deadline {
            let remainingMs = Int32(max(10, min(500, (deadline - ProcessInfo.processInfo.systemUptime) * 1000)))
            var pfds = [
                pollfd(fd: listenerFD, events: Int16(POLLIN), revents: 0),
                pollfd(fd: clientFD, events: clientConnected ? 0 : Int16(POLLOUT), revents: 0)
            ]
            let ready = Darwin.poll(&pfds, nfds_t(pfds.count), remainingMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if ready == 0 { continue }

            if !clientConnected && (pfds[1].revents & Int16(POLLOUT | POLLERR | POLLHUP)) != 0 {
                var soErr: Int32 = 0
                var soLen = socklen_t(MemoryLayout<Int32>.size)
                _ = Darwin.getsockopt(clientFD, SOL_SOCKET, SO_ERROR, &soErr, &soLen)
                if soErr != 0 {
                    return false
                }
                clientConnected = true
            }

            if (pfds[0].revents & Int16(POLLIN)) != 0 {
                var peerAddr = sockaddr_in()
                var peerLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let acceptedFD = withUnsafeMutablePointer(to: &peerAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.accept(listenerFD, $0, &peerLen)
                    }
                }
                if acceptedFD >= 0 {
                    defer { Darwin.close(acceptedFD) }
                    if let peerIP = ipv4String(peerAddr.sin_addr), peerIP == targetIP {
                        return true
                    }
                }
            }
        }

        return false
    }

    // MARK: - Routing Table Classification (WireGuard vs LocalDevVPN /32 utun*)

    private static func classifyLoopbackRouteBackend(targetIP: String) -> LCLoopbackBackend {
        guard let sourceIP = udpRouteSourceIP(to: targetIP) else {
            return .none
        }
        let defaultSource = udpRouteSourceIP(to: defaultRouteProbeIP)

        let tunnelInterfaces = activeTunnelIPv4Interfaces()
        guard tunnelInterfaces.contains(where: { $0.ipv4 == sourceIP }) else {
            return .none
        }

        // If the same interface is also the global default route, still check if it's our 10.7.0.10 WireGuard tunnel.
        if sourceIP == wireGuardLocalIP {
            return .wireGuardReflector
        }
        if defaultSource != sourceIP {
            return .localDevVPN
        }
        return .localDevVPN
    }

    private static func udpRouteSourceIP(to destinationIP: String) -> String? {
        var remote = sockaddr_in()
        remote.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        remote.sin_family = sa_family_t(AF_INET)
        remote.sin_port = UInt16(9).bigEndian
        guard destinationIP.withCString({ Darwin.inet_pton(AF_INET, $0, &remote.sin_addr) }) == 1 else {
            return nil
        }

        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        let connected = withUnsafePointer(to: &remote) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }

        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard named == 0, local.sin_addr.s_addr != 0 else { return nil }
        return ipv4String(local.sin_addr)
    }

    private static func activeTunnelIPv4Interfaces() -> [(name: String, ipv4: String)] {
        var results: [(name: String, ipv4: String)] = []
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard Darwin.getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return results
        }
        defer { Darwin.freeifaddrs(first) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  let namePtr = current.pointee.ifa_name,
                  let addrPtr = current.pointee.ifa_addr,
                  Int32(addrPtr.pointee.sa_family) == AF_INET else {
                continue
            }
            let name = String(cString: namePtr)
            guard name.hasPrefix("utun") || name.hasPrefix("ipsec") else { continue }
            let sinAddr = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if let ip = ipv4String(sinAddr) {
                results.append((name: name, ipv4: ip))
            }
        }
        return results
    }

    private static func ipv4String(_ addr: in_addr) -> String? {
        var mutableAddr = addr
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard Darwin.inet_ntop(AF_INET, &mutableAddr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return nil
        }
        let endIndex = buffer.firstIndex(of: 0) ?? buffer.count
        return String(decoding: buffer[..<endIndex].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func isGlobalIPv6(_ addr: in6_addr) -> Bool {
        var copy = addr
        return withUnsafeBytes(of: &copy) { raw -> Bool in
            guard raw.count == 16 else { return false }
            let b0 = raw[0]
            let b1 = raw[1]
            // Reject unspecified (::) and loopback (::1).
            let allFirst15Zero = (0..<15).allSatisfy { raw[$0] == 0 }
            if allFirst15Zero && (raw[15] == 0 || raw[15] == 1) {
                return false
            }
            // Reject link-local fe80::/10 and multicast ff00::/8.
            if b0 == 0xFE && (b1 & 0xC0) == 0x80 {
                return false
            }
            if b0 == 0xFF {
                return false
            }
            return true
        }
    }

    private static func queryDeveloperModeStatus() -> Bool? {
        var status: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let rc = Darwin.sysctlbyname("security.mac.amfi.developer_mode_status", &status, &size, nil, 0)
        guard rc == 0 else { return nil }
        return status != 0
    }

    private static func setNonBlocking(_ fd: Int32) -> Bool {
        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else { return false }
        return Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0
    }
}
