//
//  LCSelfSignerKeychain.swift
//  LiveContainerSwiftUI
//
//  Isolated host-only Keychain storage for SelfSigner credentials, certificates,
//  ADI state blobs, and pairing files. NEVER writes to guest .shared.* access groups.
//

import Foundation
import Security

enum LCSelfSignerKeychain {
    private static let service = "com.kdt.livecontainer.selfsigner"

    /// Resolves the host-only Keychain access group (`<TeamID>.com.kdt.livecontainer.host`),
    /// matching LCSharedUtils host isolation so guest apps never see signer secrets.
    private static var hostAccessGroup: String? {
        if let teamID = LCSharedUtils.teamIdentifier(), !teamID.isEmpty {
            return "\(teamID).com.kdt.livecontainer.host"
        }
        return nil
    }

    private static func baseQuery(account: String, accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    // MARK: - Low-Level Data CRUD

    @discardableResult
    static func saveData(_ data: Data, forKey key: String) -> Bool {
        let groups: [String?] = hostAccessGroup != nil ? [hostAccessGroup, nil] : [nil]
        for group in groups {
            var query = baseQuery(account: key, accessGroup: group)
            SecItemDelete(query as CFDictionary)
            query[kSecValueData as String] = data
            query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let status = SecItemAdd(query as CFDictionary, nil)
            if status == errSecSuccess {
                return true
            }
            if status != errSecMissingEntitlement {
                return false
            }
        }
        return false
    }

    static func loadData(forKey key: String) -> Data? {
        let groups: [String?] = hostAccessGroup != nil ? [hostAccessGroup, nil] : [nil]
        for group in groups {
            var query = baseQuery(account: key, accessGroup: group)
            query[kSecReturnData as String] = kCFBooleanTrue
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data {
                return data
            }
        }
        return nil
    }

    static func deleteData(forKey key: String) {
        let groups: [String?] = hostAccessGroup != nil ? [hostAccessGroup, nil] : [nil]
        for group in groups {
            let query = baseQuery(account: key, accessGroup: group)
            SecItemDelete(query as CFDictionary)
        }
    }

    static func saveString(_ string: String, forKey key: String) -> Bool {
        saveData(Data(string.utf8), forKey: key)
    }

    static func loadString(forKey key: String) -> String? {
        guard let data = loadData(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - Namespaced Account Secrets

    private static func normalized(_ accountID: String) -> String {
        accountID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func saveSessionData(_ data: Data, accountID: String) -> Bool {
        saveData(data, forKey: "acct.\(normalized(accountID)).session")
    }

    static func loadSessionData(accountID: String) -> Data? {
        loadData(forKey: "acct.\(normalized(accountID)).session")
    }

    static func deleteSessionData(accountID: String) {
        deleteData(forKey: "acct.\(normalized(accountID)).session")
    }

    static func renewalKey(_ accountID: String) -> String {
        "acct.\(normalized(accountID)).developerRenewal"
    }

    static func anisetteHostKey(_ accountID: String) -> String {
        "acct.\(normalized(accountID)).anisetteHost"
    }

    static func saveP12(_ p12Data: Data, password: String, accountID: String, teamID: String) -> Bool {
        let prefix = "acct.\(normalized(accountID)).team.\(teamID)"
        let ok1 = saveData(p12Data, forKey: "\(prefix).p12")
        let ok2 = saveString(password, forKey: "\(prefix).p12pass")
        return ok1 && ok2
    }

    static func loadP12(accountID: String, teamID: String) -> (data: Data, password: String)? {
        let prefix = "acct.\(normalized(accountID)).team.\(teamID)"
        guard let data = loadData(forKey: "\(prefix).p12") else { return nil }
        let pass = loadString(forKey: "\(prefix).p12pass") ?? ""
        return (data, pass)
    }

    static func deleteP12(accountID: String, teamID: String) {
        let prefix = "acct.\(normalized(accountID)).team.\(teamID)"
        deleteData(forKey: "\(prefix).p12")
        deleteData(forKey: "\(prefix).p12pass")
    }

    static func deleteAllSecrets(forAccountID accountID: String, teamIDs: [String]) {
        deleteData(forKey: "acct.\(normalized(accountID)).session")
        deleteData(forKey: renewalKey(accountID))
        deleteData(forKey: anisetteHostKey(accountID))
        for teamID in teamIDs {
            deleteP12(accountID: accountID, teamID: teamID)
        }
    }

    // MARK: - Per-Host ADI Isolation (Reuse Provisioned Identities)

    private static let adiKeyPrefix = "anisette.adi."
    private static let legacyAdiKeyPrefix = "anisette.adi.family."

    /// An ADI identity only works with the ADI library (and client identity) that
    /// minted it. Sharing one blob across servers or families produces Apple GSA
    /// `-45061 not provisioned for this server` and `-29004 environment mismatch`.
    /// Store one blob per server host; keep legacy family keys only for migration.
    private static func hostKey(_ host: String) -> String {
        "\(adiKeyPrefix)host.\(host.lowercased())"
    }

    private static func blobSerialKey(_ host: String) -> String {
        "\(adiKeyPrefix)host.\(host.lowercased()).serial"
    }

    static func saveADIBlob(_ data: Data, host: String, serialNumber: String? = nil) {
        _ = saveData(data, forKey: hostKey(host))
        if let serialNumber {
            _ = saveString(serialNumber, forKey: blobSerialKey(host))
        }
    }

    static func loadADIBlob(host: String) -> Data? {
        loadData(forKey: hostKey(host))
    }

    /// The serial the cached identity was minted with. Missing means an older
    /// cached blob, whose serial isn't known.
    static func loadADIBlobSerial(host: String) -> String? {
        loadString(forKey: blobSerialKey(host))
    }

    static func clearADIBlob(host: String) {
        deleteData(forKey: hostKey(host))
        deleteData(forKey: blobSerialKey(host))
    }

    static func loadLegacyADIBlob(family: LCADIServerFamily) -> Data? {
        loadData(forKey: "\(adiKeyPrefix)\(family.rawValue)")
    }

    static func saveADIBlob(_ data: Data, family: LCADIServerFamily) {
        _ = saveData(data, forKey: "\(adiKeyPrefix)\(family.rawValue)")
    }

    static func clearADIBlob(family: LCADIServerFamily) {
        deleteData(forKey: "\(adiKeyPrefix)\(family.rawValue)")
    }

    /// Removes all ADI identities so the next sign-in can re-provision if needed.
    static func clearAllADIBlobs() {
        let groups: [String?] = hostAccessGroup != nil ? [hostAccessGroup, nil] : [nil]
        for group in groups {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecReturnAttributes as String: kCFBooleanTrue as Any,
                kSecMatchLimit as String: kSecMatchLimitAll
            ]
            if let group {
                query[kSecAttrAccessGroup as String] = group
            }
            var result: AnyObject?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let items = result as? [[String: Any]] else { continue }
            for item in items {
                guard let account = item[kSecAttrAccount as String] as? String,
                      account.hasPrefix(adiKeyPrefix) else { continue }
                deleteData(forKey: account)
            }
        }
    }

    static func loadOrCreateAnisetteDeviceUUID() -> UUID {
        let key = "anisette.device.uuid"
        if let raw = loadString(forKey: key), let uuid = UUID(uuidString: raw) {
            return uuid
        }
        let fresh = UUID()
        _ = saveString(fresh.uuidString, forKey: key)
        return fresh
    }

    // MARK: - Pairing Files (Stored Securely; Never Auto-Deleted on Parse Error)

    static func saveRPPairingData(_ data: Data) -> Bool {
        saveData(data, forKey: "pairing.rppairing")
    }

    static func loadRPPairingData() -> Data? {
        loadData(forKey: "pairing.rppairing")
    }

    static func deleteRPPairingData() {
        deleteData(forKey: "pairing.rppairing")
    }

    static func saveLockdownPairingData(_ data: Data) -> Bool {
        saveData(data, forKey: "pairing.lockdown")
    }

    static func loadLockdownPairingData() -> Data? {
        loadData(forKey: "pairing.lockdown")
    }

    static func deleteLockdownPairingData() {
        deleteData(forKey: "pairing.lockdown")
    }

    static func savePairingHostIdentity(_ data: Data) -> Bool {
        saveData(data, forKey: "pairing.host_identity")
    }

    static func loadPairingHostIdentity() -> Data? {
        loadData(forKey: "pairing.host_identity")
    }

    /// Sanitizes error/log text before exposing it to UI logs or AI Agent outputs.
    static func scrubSensitiveTokens(_ raw: String) -> String {
        var text = raw
        let patterns = [
            #"(?i)(password|pwd|token|authToken|machinePassword|X-Apple-GS-Token|X-Apple-I-MD|private_key)\s*[:=]\s*[^\s,;}"']+"#,
            #"-----BEGIN [A-Z0-9 ]+-----[\s\S]*?-----END [A-Z0-9 ]+-----"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(text.startIndex..., in: text)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "[REDACTED]")
            }
        }
        return text
    }
}
