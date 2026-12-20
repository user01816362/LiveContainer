//
//  LCWireGuardNoiseEngine.swift
//  LiveContainerSwiftUI
//
//  Pure-Swift WireGuard `Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s` state machine
//  for local loopback reflection.
//

import CryptoKit
import Darwin
import Foundation

// MARK: - WireGuard Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s State Machine

final class LCWireGuardNoiseEngine {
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
