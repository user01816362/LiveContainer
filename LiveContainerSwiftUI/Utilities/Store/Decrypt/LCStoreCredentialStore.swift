//  LCStoreCredentialStore.swift
//  LiveContainerSwiftUI
//
//  A 16-byte per-account FairPlay credential is sensitive Store state. It is
//  kept separate from Self-Signer's Developer Portal session and never echoed
//  into Agent chat, logs or tool errors.

import Foundation
import Security

enum LCStoreCredentialError: LocalizedError, Sendable {
    case invalidFormat
    case saveFailed(OSStatus)
    case loadFailed(OSStatus)
    case deleteFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidFormat:
            "A credential must be exactly 16 bytes, or 32 hexadecimal characters."
        case .saveFailed(let status): "Keychain save failed (\(status))."
        case .loadFailed(let status): "Keychain read failed (\(status))."
        case .deleteFailed(let status): "Keychain credential removal failed (\(status))."
        }
    }

    var localizationKey: String {
        switch self {
        case .invalidFormat: "lc.store.decrypt.error.credentialFormat"
        case .saveFailed: "lc.store.decrypt.error.keychainSave"
        case .loadFailed: "lc.store.decrypt.error.keychainLoad"
        case .deleteFailed: "lc.store.decrypt.error.keychainDelete"
        }
    }
}

enum LCStoreCredentialStore {
    private static let service = "com.kdt.livecontainer.store.fairplay.credential"
    private static let account = "primary"

    private static var accessGroups: [String?] {
        guard let teamID = LCSharedUtils.teamIdentifier(), !teamID.isEmpty else { return [nil] }
        return ["\(teamID).com.kdt.livecontainer.host", nil]
    }

    private static func baseQuery(accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    static func hasCredential() -> Bool { load() != nil }

    static func credentials() -> [Data] {
        guard let credential = load() else { return [] }
        return [credential]
    }

    /// Accepts a raw 16-byte file or a 32-character hex string (optional
    /// whitespace and `0x` prefix). Nothing is logged.
    static func parse(_ text: String) throws -> Data {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X")
            ? String(trimmed.dropFirst(2)) : trimmed
        let compact = hex.filter { !$0.isWhitespace }
        guard compact.count == 32, compact.allSatisfy(\.isHexDigit) else {
            throw LCStoreCredentialError.invalidFormat
        }
        var bytes = Data()
        bytes.reserveCapacity(16)
        var index = compact.startIndex
        while index < compact.endIndex {
            let next = compact.index(index, offsetBy: 2)
            guard let byte = UInt8(compact[index..<next], radix: 16) else {
                throw LCStoreCredentialError.invalidFormat
            }
            bytes.append(byte)
            index = next
        }
        guard bytes.count == 16 else { throw LCStoreCredentialError.invalidFormat }
        return bytes
    }

    static func validate(_ data: Data) throws -> Data {
        guard data.count == 16 else { throw LCStoreCredentialError.invalidFormat }
        return data
    }

    @discardableResult
    static func save(_ credential: Data) throws -> Data {
        let value = try validate(credential)
        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var lastStatus: OSStatus = errSecMissingEntitlement
        var saved = false
        for group in accessGroups {
            let query = baseQuery(accessGroup: group)
            let addStatus = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
            if addStatus == errSecSuccess {
                saved = true
                break
            }
            if addStatus == errSecDuplicateItem {
                let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
                if updateStatus == errSecSuccess {
                    saved = true
                    break
                }
                lastStatus = updateStatus
            } else {
                lastStatus = addStatus
            }
            if lastStatus != errSecMissingEntitlement { break }
        }
        guard saved else { throw LCStoreCredentialError.saveFailed(lastStatus) }
        return value
    }

    static func load() -> Data? {
        for group in accessGroups {
            var query = baseQuery(accessGroup: group)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            if status == errSecMissingEntitlement || status == errSecItemNotFound { continue }
            guard status == errSecSuccess, let data = item as? Data, data.count == 16 else { return nil }
            return data
        }
        return nil
    }

    static func delete() throws {
        for group in accessGroups {
            let status = SecItemDelete(baseQuery(accessGroup: group) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound || status == errSecMissingEntitlement else {
                throw LCStoreCredentialError.deleteFailed(status)
            }
        }
    }

}
