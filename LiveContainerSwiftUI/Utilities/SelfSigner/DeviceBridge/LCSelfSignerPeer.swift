import Foundation
import Darwin

struct LCSelfSignerPeer: Sendable {
    let name: String
    let model: String?
    let udid: String
    let address: String
    let pairing: Data
}

extension LCSelfSignerDeviceBridge {
    nonisolated static func peerIPv4(_ fd: Int32) -> String? {
        var peer = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let ok = withUnsafeMutablePointer(to: &peer) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getpeername(fd, $0, &length) == 0 &&
                    getnameinfo($0, length, &buffer, socklen_t(NI_MAXHOST), nil, 0, NI_NUMERICHOST) == 0
            }
        }
        guard ok else { return nil }
        let ip = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            .replacingOccurrences(of: "::ffff:", with: "")
        var addr = in_addr()
        guard inet_pton(AF_INET, ip, &addr) == 1, !ip.hasPrefix("127."), ip != "10.7.0.1" else { return nil }
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let local = entry.pointee.ifa_addr, local.pointee.sa_family == AF_INET else { continue }
            if local.withMemoryRebound(to: sockaddr_in.self, capacity: 1, { $0.pointee.sin_addr.s_addr }) == addr.s_addr {
                return nil
            }
        }
        return ip
    }

    func pairNearby(onPIN: @escaping @Sendable (String) -> Void) async throws -> LCSelfSignerPeer {
        let result = try await startInAppPairing(hostName: "LiveContainer Nearby", temporaryPeer: true, onPIN: onPIN)
        // A nearby peer isn't saved in Settings, so nothing is waiting on this
        // connection. Close it once the handshake has the record.
        closePairingConnection(result.connectionFD)
        try Task.checkCancellation()
        guard let address = result.peerAddress else {
            throw LCSelfSignerError.pairingFailed("lc.nearby.network".loc)
        }
        let id = try await queryDeviceUDID(rpPairingData: result.rpPairingData, peerHost: address)
        if let expected = result.udid, !expected.isEmpty, expected.caseInsensitiveCompare(id) != .orderedSame {
            throw LCSelfSignerError.pairingFailed("lc.nearby.mismatch".loc)
        }
        return LCSelfSignerPeer(name: result.deviceName ?? "lc.nearby.nearby".loc, model: result.deviceModel,
                                udid: id, address: address, pairing: result.rpPairingData)
    }
}
