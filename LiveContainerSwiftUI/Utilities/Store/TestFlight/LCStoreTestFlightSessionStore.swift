import Foundation
import Security

struct LCStoreTestFlightAccount: Sendable {
    let accountIdentifier: String
    let accountID: String
    let hardwareIdentifier: Data
    let serializedSession: Data
}

enum LCStoreTestFlightSessionError: LocalizedError, Sendable {
    case invalidRecord
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidRecord: "The saved TestFlight session is invalid. Sign in again."
        case .keychain(let status): "Could not securely access the TestFlight session (\(status))."
        }
    }
}

enum LCStoreTestFlightSessionStore {
    private static let service = "com.kdt.livecontainer.store.testflight.session"
    private static let key = "primary"

    private struct Record: Codable {
        let version: Int
        let accountIdentifier: String
        let accountID: String
        let hardwareIdentifier: Data
        let serializedSession: Data
    }

    private static var accessGroups: [String?] {
        guard let teamID = LCSharedUtils.teamIdentifier(), !teamID.isEmpty else { return [nil] }
        return ["\(teamID).com.kdt.livecontainer.host", nil]
    }

    private static func query(accessGroup: String?) -> [String: Any] {
        var value: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let accessGroup { value[kSecAttrAccessGroup as String] = accessGroup }
        return value
    }

    static func load() throws -> LCStoreTestFlightAccount? {
        for group in accessGroups {
            var request = query(accessGroup: group)
            request[kSecReturnData as String] = true
            request[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = SecItemCopyMatching(request as CFDictionary, &result)
            if status == errSecItemNotFound || status == errSecMissingEntitlement { continue }
            guard status == errSecSuccess, let data = result as? Data,
                  let record = try? PropertyListDecoder().decode(Record.self, from: data),
                  record.version == 1,
                  !record.accountIdentifier.isEmpty,
                  !record.accountID.isEmpty,
                  record.hardwareIdentifier.count == 20,
                  !record.serializedSession.isEmpty,
                  record.serializedSession.count <= 16 * 1024 * 1024 else {
                throw LCStoreTestFlightSessionError.keychain(status == errSecSuccess ? errSecDecode : status)
            }
            return LCStoreTestFlightAccount(
                accountIdentifier: record.accountIdentifier,
                accountID: record.accountID,
                hardwareIdentifier: record.hardwareIdentifier,
                serializedSession: record.serializedSession
            )
        }
        return nil
    }

    static func save(_ account: LCStoreTestFlightAccount) throws {
        let identifier = account.accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !identifier.isEmpty, identifier.count <= 320,
              !account.accountID.isEmpty, account.accountID.count <= 128,
              account.hardwareIdentifier.count == 20,
              !account.serializedSession.isEmpty,
              account.serializedSession.count <= 16 * 1024 * 1024 else {
            throw LCStoreTestFlightSessionError.invalidRecord
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let value = try encoder.encode(Record(
            version: 1,
            accountIdentifier: identifier,
            accountID: account.accountID,
            hardwareIdentifier: account.hardwareIdentifier,
            serializedSession: account.serializedSession
        ))
        let attributes: [String: Any] = [
            kSecValueData as String: value,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
        var lastStatus: OSStatus = errSecMissingEntitlement
        for group in accessGroups {
            let base = query(accessGroup: group)
            let added = SecItemAdd(base.merging(attributes) { _, new in new } as CFDictionary, nil)
            if added == errSecSuccess { return }
            if added == errSecDuplicateItem {
                let updated = SecItemUpdate(base as CFDictionary, attributes as CFDictionary)
                if updated == errSecSuccess { return }
                lastStatus = updated
            } else {
                lastStatus = added
            }
            if lastStatus != errSecMissingEntitlement { break }
        }
        throw LCStoreTestFlightSessionError.keychain(lastStatus)
    }

    static func delete() throws {
        var lastStatus: OSStatus = errSecMissingEntitlement
        for group in accessGroups {
            let status = SecItemDelete(query(accessGroup: group) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound || status == errSecMissingEntitlement else {
                lastStatus = status
                break
            }
        }
        if lastStatus != errSecMissingEntitlement {
            throw LCStoreTestFlightSessionError.keychain(lastStatus)
        }
    }
}
