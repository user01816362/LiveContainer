//
//  LCAgentEndpointValidator.swift
//  LiveContainerSwiftUI
//
//  Endpoint TLS/LAN validation for provider, OAuth, and Remote Builder URLs.
//

import Darwin
import Foundation

// MARK: - Endpoint Validator

enum LCAgentEndpointValidator {
    private static let zeroWidthScalars: Set<Unicode.Scalar> = [
        "\u{200B}", "\u{200C}", "\u{200D}", "\u{2060}", "\u{FEFF}"
    ]

    private static let permittedLocalSuffixes: [String] = [
        ".local",
        ".lan",
        ".home",
        ".home.arpa",
        ".internal",
        ".ts.net"
    ]

    /// Validates a provider, OAuth, or Remote Builder endpoint URL.
    /// Enforces `https://` for public hosts; permits `http://` only for
    /// `localhost`, `127.0.0.0/8`, RFC1918 private LAN IPs, Tailscale CGNAT `100.64.0.0/10`,
    /// link-local `169.254.0.0/16`, IPv6 `::1` / ULA `fc00::/7` / link-local `fe80::/10`,
    /// and local domain suffixes (`.local`, `.lan`, `.home`, `.home.arpa`, `.internal`, `.ts.net`).
    static func validate(_ urlString: String) throws -> URL {
        let trimmed = stripInvisibleAndTrim(urlString)
        guard !trimmed.isEmpty else {
            throw LCAgentError.invalidEndpointURL("Endpoint URL cannot be empty.")
        }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw LCAgentError.invalidEndpointURL("Endpoint URL must not contain whitespace.")
        }
        guard trimmed.contains("://") else {
            throw LCAgentError.invalidEndpointURL(
                "URL must start with http:// or https:// (for example, http://127.0.0.1:11434/v1)."
            )
        }
        guard let components = URLComponents(string: trimmed),
              let url = components.url,
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty,
              let rawHost = components.host,
              !rawHost.isEmpty else {
            throw LCAgentError.invalidEndpointURL("Malformed URL: \(trimmed)")
        }
        guard components.user == nil && components.password == nil else {
            throw LCAgentError.invalidEndpointURL("Endpoint URL must not contain embedded credentials.")
        }

        if scheme == "https" {
            return url
        }

        if scheme == "http" {
            let normalizedHost = normalizeHost(rawHost)
            if isPermittedLocalHTTP(host: normalizedHost) {
                return url
            }
            throw LCAgentError.invalidEndpointURL(
                "Insecure http:// is only allowed for localhost, LAN (10.x, 172.16-31.x, 192.168.x), Tailscale (100.64.x, *.ts.net), link-local, or *.local/*.lan/*.home/*.internal hosts. Use https:// for '\(normalizedHost)'."
            )
        }

        throw LCAgentError.invalidEndpointURL("Unsupported scheme '\(scheme)'. Use https:// (or http:// for local endpoints).")
    }

    /// True for loopback, RFC1918 private LAN, Tailscale/CGNAT, link-local,
    /// IPv6 ULA/link-local, and local domain suffixes — i.e. any non-public host
    /// that the Local Network privacy gate protects.
    static func isLocalOrPrivateHost(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        if host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1" {
            return true
        }
        for suffix in permittedLocalSuffixes {
            if host.hasSuffix(suffix) {
                let prefix = host.dropLast(suffix.count)
                return !prefix.isEmpty && !prefix.hasPrefix(".") && !prefix.hasSuffix(".")
            }
        }
        if let ipv4 = parseIPv4(host) {
            return isPermittedLocalIPv4(ipv4)
        }
        if host.contains(":"), isPermittedLocalIPv6(host) {
            return true
        }
        return false
    }

    /// Returns `nil` when `rawURL` is empty or valid, or a concise user-facing validation error message.
    static func validationMessage(for rawURL: String) -> String? {
        let cleaned = stripInvisibleAndTrim(rawURL)
        guard !cleaned.isEmpty else { return nil }
        do {
            _ = try validate(cleaned)
            return nil
        } catch let error as LCAgentError {
            if case .invalidEndpointURL(let detail) = error {
                return detail
            }
            return error.localizedDescription
        } catch {
            return error.localizedDescription
        }
    }

    private static func stripInvisibleAndTrim(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { !zeroWidthScalars.contains($0) })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeHost(_ host: String) -> String {
        var normalized = host.lowercased()
        if normalized.hasPrefix("[") && normalized.hasSuffix("]") {
            normalized = String(normalized.dropFirst().dropLast())
        }
        if normalized.hasSuffix(".") {
            normalized = String(normalized.dropLast())
        }
        return normalized
    }

    private static func isPermittedLocalHTTP(host: String) -> Bool {
        if host == "localhost" || host == "::1" || host == "0:0:0:0:0:0:0:1" {
            return true
        }

        for suffix in permittedLocalSuffixes {
            if host.hasSuffix(suffix) {
                let prefix = host.dropLast(suffix.count)
                if !prefix.isEmpty && !prefix.hasPrefix(".") && !prefix.hasSuffix(".") {
                    return true
                }
                return false
            }
        }

        if let ipv4 = parseIPv4(host) {
            return isPermittedLocalIPv4(ipv4)
        }

        if host.contains(":"), isPermittedLocalIPv6(host) {
            return true
        }

        return false
    }

    private static func isPermittedLocalIPv4(_ ipv4: (UInt8, UInt8, UInt8, UInt8)) -> Bool {
        // Loopback: 127.0.0.0/8 (includes 127.0.0.1)
        if ipv4.0 == 127 {
            return true
        }
        // RFC 1918: 10.0.0.0/8
        if ipv4.0 == 10 {
            return true
        }
        // RFC 1918: 172.16.0.0/12
        if ipv4.0 == 172 && (16...31).contains(ipv4.1) {
            return true
        }
        // RFC 1918: 192.168.0.0/16
        if ipv4.0 == 192 && ipv4.1 == 168 {
            return true
        }
        // Tailscale / CGNAT RFC 6598: 100.64.0.0/10 (100.64.0.0 - 100.127.255.255)
        if ipv4.0 == 100 && (64...127).contains(ipv4.1) {
            return true
        }
        // Link-local RFC 3927: 169.254.0.0/16
        if ipv4.0 == 169 && ipv4.1 == 254 {
            return true
        }
        return false
    }

    private static func isPermittedLocalIPv6(_ host: String) -> Bool {
        let withoutZone = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        var addr = in6_addr()
        let result = withoutZone.withCString { cStr in
            inet_pton(AF_INET6, cStr, &addr)
        }
        guard result == 1 else { return false }

        let bytes: [UInt8] = withUnsafeBytes(of: &addr) { Array($0) }
        guard bytes.count == 16 else { return false }

        // Loopback ::1
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 {
            return true
        }
        // ULA fc00::/7 (fc00:: - fdff::)
        if (bytes[0] & 0xFE) == 0xFC {
            return true
        }
        // Link-local fe80::/10 (fe80:: - febf::)
        if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 {
            return true
        }
        // IPv4-mapped IPv6 ::ffff:a.b.c.d
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
            return isPermittedLocalIPv4((bytes[12], bytes[13], bytes[14], bytes[15]))
        }
        return false
    }

    private static func parseIPv4(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = UInt8(part) else {
                return nil
            }
            octets.append(value)
        }
        return (octets[0], octets[1], octets[2], octets[3])
    }
}
