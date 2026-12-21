import Foundation
import Security
import AppleAuth

struct LCStoreAccountSession: Sendable {
    let accountIdentifier: String
    let accountID: String
    let storefront: String
    let requestCountryCode: String
    let propertyList: Data
}

enum LCStoreAccountError: LocalizedError, Sendable {
    case invalidCredentials
    case invalidSession
    case keychain(OSStatus)
    case native(String)

    var errorDescription: String? {
        switch self {
        case .invalidCredentials:
            "Enter your Apple Account identifier and password."
        case .invalidSession:
            "The saved App Store session is invalid. Sign in again."
        case .keychain(let status):
            "Could not securely access the App Store session (\(status))."
        case .native(let message):
            message
        }
    }

    var localizationKey: String {
        switch self {
        case .invalidCredentials: "lc.store.account.error.credentials"
        case .invalidSession: "lc.store.account.error.session"
        case .keychain: "lc.store.account.error.keychain"
        case .native: "lc.store.account.error.signIn"
        }
    }
}

enum LCStoreAccountSessionStore {
    private static let service = "com.kdt.livecontainer.store.account.session"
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

    private struct Record: Codable {
        let version: Int
        let accountIdentifier: String
        let accountID: String
        let storefront: String
        let countryCode: String
        let session: Data
    }

    static func load() throws -> LCStoreAccountSession? {
        for group in accessGroups {
            var query = baseQuery(accessGroup: group)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var value: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &value)
            if status == errSecItemNotFound || status == errSecMissingEntitlement { continue }
            guard status == errSecSuccess, let data = value as? Data,
                  let record = try? PropertyListDecoder().decode(Record.self, from: data),
                  record.version == 1, !record.accountIdentifier.isEmpty,
                  !record.accountID.isEmpty, !record.storefront.isEmpty,
                  LCStoreCatalog.countries.contains(record.countryCode),
                  let native = try? StoreSession(plist: record.session),
                  native.protocol == .configurator,
                  native.accountID == record.accountID,
                  native.storefront == record.storefront else {
                throw LCStoreAccountError.keychain(status == errSecSuccess ? errSecDecode : status)
            }
            return LCStoreAccountSession(
                accountIdentifier: record.accountIdentifier,
                accountID: record.accountID,
                storefront: record.storefront,
                requestCountryCode: LCStorefront.country(record.storefront) ?? record.countryCode,
                propertyList: native.plist
            )
        }
        return nil
    }

    static func save(_ session: StoreSession, accountIdentifier: String, countryCode: String) throws -> LCStoreAccountSession {
        let cleanIdentifier = accountIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCountry = countryCode.uppercased()
        guard !cleanIdentifier.isEmpty, cleanIdentifier.count <= 320,
              LCStoreCatalog.countries.contains(normalizedCountry),
              session.plist.count <= 16 * 1024 * 1024,
              session.protocol == .configurator,
              !session.accountID.isEmpty, !session.storefront.isEmpty else {
            throw LCStoreAccountError.invalidSession
        }
        let record = Record(
            version: 1,
            accountIdentifier: cleanIdentifier,
            accountID: session.accountID,
            storefront: session.storefront,
            countryCode: normalizedCountry,
            session: session.plist
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(record)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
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
        guard saved else { throw LCStoreAccountError.keychain(lastStatus) }
        return LCStoreAccountSession(
            accountIdentifier: cleanIdentifier,
            accountID: session.accountID,
            storefront: session.storefront,
            requestCountryCode: normalizedCountry,
            propertyList: session.plist
        )
    }

    /// Only removes this device's stored Store session. Apple Account passwords
    /// and Developer Portal sessions are never stored or touched here.
    static func delete() throws {
        for group in accessGroups {
            let status = SecItemDelete(baseQuery(accessGroup: group) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound || status == errSecMissingEntitlement else {
                throw LCStoreAccountError.keychain(status)
            }
        }
        let directory = try stateDirectoryURL()
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    static func stateDirectory() throws -> URL {
        let directory = try stateDirectoryURL()
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = directory
        try mutable.setResourceValues(values)
        return directory
    }

    static func protectStateFiles() throws {
        let directory = try stateDirectoryURL()
        let fm = FileManager.default
        guard let items = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        ) else { return }
        for case let url as URL in items {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            guard values.isSymbolicLink != true,
                  values.isRegularFile == true || values.isDirectory == true else { continue }
            try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        }
    }

    private static func stateDirectoryURL() throws -> URL {
        let fm = FileManager.default
        let applicationSupport = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
        return applicationSupport
            .appendingPathComponent("LiveContainer", isDirectory: true)
            .appendingPathComponent("Store/Configurator", isDirectory: true)
    }
}
