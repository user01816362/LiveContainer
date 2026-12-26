//  LCRemoteInstallEndpointValidator.swift
//  LiveContainerSwiftUI
//
//  Validates a manually entered peer LAN address using only private IPv4
//  ranges and rejects this device's own interfaces.

import Darwin
import Foundation

enum LCRemoteInstallEndpointValidator {
    static func normalizeAndValidate(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var storage = in_addr()
        guard !trimmed.contains(":"), !trimmed.contains("/"),
              inet_pton(AF_INET, trimmed, &storage) == 1 else {
            throw LCRemoteInstallError.invalidIPv4
        }
        let parts = trimmed.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else {
            throw LCRemoteInstallError.invalidIPv4
        }
        let a = parts[0], b = parts[1]
        let privateRange = (a == 192 && b == 168) || (a == 10) || (a == 172 && (16...31).contains(b))
        guard privateRange else { throw LCRemoteInstallError.nonPrivateIPv4 }
        guard !isOwnAddress(trimmed) else { throw LCRemoteInstallError.ownAddress }
        return trimmed
    }

    static func ownWiFiIPv4() -> String? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let ip = string(for: addr)
            if let ip, !ip.hasPrefix("127.") { return ip }
        }
        return nil
    }

    static func isOwnAddress(_ candidate: String) -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return false }
        defer { freeifaddrs(first) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            if string(for: addr) == candidate { return true }
        }
        return false
    }

    private static func string(for addr: UnsafePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &buffer,
                          socklen_t(NI_MAXHOST), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self)
    }
}
