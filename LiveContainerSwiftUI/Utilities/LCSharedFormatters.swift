//
//  LCSharedFormatters.swift
//  LiveContainerSwiftUI
//
//  Shared thread-safe formatting, streaming SHA-256 hashing, and built-in
//  SideStore Keychain certificate helpers for LiveContainer.
//

import CryptoKit
import Foundation
import Security

enum LCSharedFormatters {
    /// Formats a byte count using the thread-safe `.file` count style.
    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    /// Formats a `Date` as an ISO-8601 string using Swift's concurrency-safe `Date.ISO8601FormatStyle`.
    static func iso8601String(from date: Date = Date(), fractionalSeconds: Bool = false) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: fractionalSeconds).format(date)
    }

    /// Parses an ISO-8601 timestamp string (with or without fractional seconds).
    static func date(fromISO8601 string: String) -> Date? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let parsed = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
            return parsed
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(trimmed)
    }

    /// Computes the lowercase hex SHA-256 digest of a file using streaming reads.
    static func sha256Hex(ofFileAt url: URL, chunkSize: Int = 256 * 1024) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let readSize = max(4096, chunkSize)
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: readSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Reads the signing certificate and optional password stored by built-in SideStore in Keychain.
    static func readBuiltInSideStoreCertificate() -> (certData: Data, password: String)? {
        let certQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "signingCertificate",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrService as String: "com.kdt.livecontainer",
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(certQuery as CFDictionary, &item)
        guard status == errSecSuccess,
              let certData = item as? Data,
              !certData.isEmpty else {
            return nil
        }

        let passwordQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "signingCertificatePassword",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrService as String: "com.kdt.livecontainer",
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]

        var passwordItem: CFTypeRef?
        let passwordStatus = SecItemCopyMatching(passwordQuery as CFDictionary, &passwordItem)
        var password = ""
        if passwordStatus == errSecSuccess,
           let passwordData = passwordItem as? Data,
           let pwd = String(data: passwordData, encoding: .utf8) {
            password = pwd
        }

        return (certData: certData, password: password)
    }
}
