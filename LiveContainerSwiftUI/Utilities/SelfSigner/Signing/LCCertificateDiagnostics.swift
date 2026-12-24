//
//  LCCertificateDiagnostics.swift
//  LiveContainerSwiftUI
//
//  Reads Apple's embedded.mobileprovision and a PKCS#12 signing identity to
//  report exactly what a signed LiveContainer can and cannot do.
//
//  Grounded in Apple TN3125 (provisioning profile allowlist), TN2318/TN2319
//  (get-task-allow, entitlements matching), TN2415, and the Keychain Sharing
//  documentation. A .p12 carries the identity; entitlements and app limits
//  come from the .mobileprovision and the app's code signature.
//

import CryptoKit
import Foundation
import Security
import SideSign

/// Certificate family inferred from the Apple-issued subject Common Name
/// (same heuristic used by zsign's DetectCertType) and the profile flags.
enum LCCertificateKind: String, Sendable {
    case development = "Development"
    case adHoc = "Ad Hoc Distribution"
    case enterprise = "Enterprise"
    case appStore = "App Store Distribution"
    case unknown = "Unknown"

    var supportsJIT: Bool { self == .development }
}

struct LCCertificateImportPreview: Sendable {
    let commonName: String
    let teamID: String?
    let serialHex: String
    let fingerprint: String
    let kind: LCCertificateKind
    let expiresAt: Date?
    let isExpired: Bool
    let errorMessage: String?

    var isValid: Bool { errorMessage == nil }
}

struct LCCertificateDiagnosticReport: Sendable {
    let profileName: String?
    let profileTeamID: String?
    let profileAppID: String?
    let profileExpiration: Date?
    let profileKind: LCCertificateKind
    let getTaskAllow: Bool?
    let isFreePersonalTeam: Bool
    let isProfileExpired: Bool
    let appGroups: [String]
    let memoryEntitlements: [String: Bool]
    let requiredKeychainGroups: Int
    let presentKeychainGroups: Int
    let bundleIDMatchesProfile: Bool
    let certificateCommonName: String?
    let certificateTeamID: String?
    let certificateKind: LCCertificateKind
    let certificateFingerprint: String?
    let warnings: [String]

    var keychainSeparationReady: Bool {
        presentKeychainGroups >= requiredKeychainGroups
    }

    var appLimitPolicy: String {
        isFreePersonalTeam
            ? "Free Personal Team: 3 active sideloaded apps and 10 App IDs per 7 days. Guest apps inside LiveContainer are not capped."
            : "Paid Team: no 3-app sideload cap and no 7-day expiry (100 registered devices per year). Guest apps inside LiveContainer are not capped."
    }
}

enum LCCertificateDiagnostics {
    /// 129 groups for LiveContainer main (host + 128 shared); 128 for LiveProcess.
    /// 128 shared container groups + 1 host group from entitlements.xml.
    static let requiredKeychainGroupCount = 129

    /// Reads the XML plist embedded inside CMS-wrapped `embedded.mobileprovision`.
    static func profileDictionary(at url: URL) -> [String: Any]? {
        guard let raw = try? Data(contentsOf: url),
              raw.count <= 4 * 1024 * 1024,
              let start = raw.range(of: Data("<plist".utf8)),
              let end = raw.range(of: Data("</plist>".utf8), in: start.lowerBound..<raw.endIndex) else {
            return nil
        }
        let xml = Data(raw[start.lowerBound..<end.upperBound])
        return try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any]
    }

    static func installedProfileDictionary() -> [String: Any]? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") else {
            return nil
        }
        return profileDictionary(at: url)
    }

    /// Parses a user-supplied .p12/.pfx without storing it, for import previews.
    static func preview(p12Data: Data, password: String) -> LCCertificateImportPreview {
        let teamID = LCUtils.getCertTeamId(withKeyData: p12Data, password: password)
        guard let identity = try? SigningIdentity.load(p12Data: p12Data, password: password, teamID: teamID ?? "") else {
            return LCCertificateImportPreview(
                commonName: "Unreadable certificate",
                teamID: teamID,
                serialHex: "",
                fingerprint: "",
                kind: .unknown,
                expiresAt: nil,
                isExpired: false,
                errorMessage: "Could not read the PKCS#12 identity. Check the password and try again."
            )
        }
        let expiresAt = (try? SideSign.KeyStore(p12Data: p12Data, password: password))?.certificate.notAfter
        let isExpired = expiresAt.map { $0 < Date() } ?? false
        let serialHex = identity.serialDER.map { String(format: "%02x", $0) }.joined()
        let fingerprint = SHA256.hash(data: identity.leafCertDER)
            .map { String(format: "%02x", $0) }.joined()
        return LCCertificateImportPreview(
            commonName: identity.commonName,
            teamID: teamID,
            serialHex: serialHex,
            fingerprint: fingerprint,
            kind: kind(fromCommonName: identity.commonName),
            expiresAt: expiresAt,
            isExpired: isExpired,
            errorMessage: nil
        )
    }

    static func inspectInstalledApp() -> LCCertificateDiagnosticReport {
        let profile = installedProfileDictionary()
        let entitlements = profile?["Entitlements"] as? [String: Any]
        let profileTeamID = (profile?["TeamIdentifier"] as? [String])?.first
            ?? entitlements?["com.apple.developer.team-identifier"] as? String
        let profileAppID = entitlements?["application-identifier"] as? String
        let getTaskAllow = entitlements?["get-task-allow"] as? Bool
        let hasProvisionedDevices = (profile?["ProvisionedDevices"] as? [String])?.isEmpty == false
        let provisionsAllDevices = (profile?["ProvisionsAllDevices"] as? Bool) ?? false
        let appGroups = entitlements?["com.apple.security.application-groups"] as? [String] ?? []
        let memoryEntitlements: [String: Bool] = [
            "com.apple.developer.kernel.increased-memory-limit": entitlements?["com.apple.developer.kernel.increased-memory-limit"] as? Bool ?? false,
            "com.apple.developer.kernel.extended-virtual-addressing": entitlements?["com.apple.developer.kernel.extended-virtual-addressing"] as? Bool ?? false,
            "com.apple.developer.kernel.increased-debugging-memory-limit": entitlements?["com.apple.developer.kernel.increased-debugging-memory-limit"] as? Bool ?? false
        ]
        let profileKeychainPatterns = entitlements?["keychain-access-groups"] as? [String] ?? []

        let profileKind = kind(
            fromCommonName: nil,
            getTaskAllow: getTaskAllow,
            hasProvisionedDevices: hasProvisionedDevices,
            provisionsAllDevices: provisionsAllDevices,
            hasAppStoreReceiptEntitlement: entitlements?["beta-reports-active"] != nil
        )

        // Apple's free Personal Team profiles are short-lived local provisions
        // with at most 3 devices and 7-day validity (developer.apple.com/help/account).
        let deviceCount = (profile?["ProvisionedDevices"] as? [String])?.count ?? 0
        let expiresWithinWeek = (profile?["ExpirationDate"] as? Date).map { $0.timeIntervalSinceNow < 8 * 86_400 } ?? false
        let isFree = profile?["ProvisionsAllDevices"] == nil
            && hasProvisionedDevices
            && deviceCount <= 3
            && getTaskAllow == true
            && expiresWithinWeek

        let required = requiredKeychainGroupCount
        let teamPrefix = profileTeamID.map { "\($0)." } ?? ""
        var presentGroups = 0
        if !teamPrefix.isEmpty {
            if profileKeychainPatterns.contains(where: { $0 == "\(teamPrefix)*" || $0 == "*" }) {
                // TN3125: profile allowlist wildcard permits any group under the team prefix.
                presentGroups = required
            } else {
                let mainExec = Bundle.main.executablePath.flatMap {
                    getExecutableEntitlementXML($0)
                }
                var binaryGroups: [String] = []
                if let xmlData = mainExec?.data(using: .utf8),
                   let dict = (try? PropertyListSerialization.propertyList(from: xmlData, format: nil)) as? [String: Any],
                   let groups = dict["keychain-access-groups"] as? [String] {
                    binaryGroups = groups
                }
                for i in 0..<required {
                    let expected = i == 0
                        ? "\(teamPrefix)com.kdt.livecontainer.host"
                        : "\(teamPrefix)com.kdt.livecontainer.shared\(i == 1 ? "" : ".\(i - 1)")"
                    if binaryGroups.contains(expected) { presentGroups += 1 }
                }
            }
        }

        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let expectedAppID = profileTeamID.map { "\($0).\(bundleID)" }
        let bundleMatches = profileAppID.map { $0 == expectedAppID || $0 == "\(profileTeamID ?? "").*" } ?? false

        var certPreview: LCCertificateImportPreview?
        if let data = LCUtils.certificateData(), let password = LCSharedUtils.certificatePassword() {
            certPreview = preview(p12Data: data, password: password)
        }

        let expiry = profile?["ExpirationDate"] as? Date
        let isExpired = expiry.map { $0 < Date() } ?? false
        var warnings: [String] = []
        if getTaskAllow != true {
            warnings.append("get-task-allow is false: this profile cannot attach a debugger or provide JIT. Use a Development certificate/profile.")
        }
        if profileAppID == nil {
            warnings.append("No application-identifier in embedded.mobileprovision.")
        } else if !bundleMatches {
            warnings.append("Bundle ID does not match the profile's application-identifier. Re-sign LiveContainer with a matching bundle ID.")
        }
        if presentGroups < required {
            warnings.append("Keychain Sharing is missing \(required - presentGroups) of \(required) required keychain access groups. LiveContainer works, but 128-container keychain separation is off. Add them to your App ID's Keychain Sharing capability (or use a wildcard team profile) and re-sign.")
        }
        if appGroups.isEmpty {
            warnings.append("No App Group in the profile; host container sharing and multitasking need at least one.")
        }
        if isExpired {
            warnings.append("The embedded provisioning profile has expired; refresh with a valid profile.")
        }
        if let certPreview, !certPreview.isValid {
            warnings.append(certPreview.errorMessage ?? "The signing certificate is unreadable.")
        } else if let certPreview, certPreview.teamID != profileTeamID, let certTeam = certPreview.teamID {
            warnings.append("Certificate team (\(certTeam)) does not match the profile team (\(profileTeamID ?? "unknown")). Re-sign with a matching certificate.")
        }

        return LCCertificateDiagnosticReport(
            profileName: profile?["Name"] as? String,
            profileTeamID: profileTeamID,
            profileAppID: profileAppID,
            profileExpiration: expiry,
            profileKind: profileKind,
            getTaskAllow: getTaskAllow,
            isFreePersonalTeam: isFree,
            isProfileExpired: isExpired,
            appGroups: appGroups,
            memoryEntitlements: memoryEntitlements,
            requiredKeychainGroups: required,
            presentKeychainGroups: presentGroups,
            bundleIDMatchesProfile: bundleMatches,
            certificateCommonName: certPreview?.commonName,
            certificateTeamID: certPreview?.teamID,
            certificateKind: certPreview?.kind ?? .unknown,
            certificateFingerprint: certPreview?.fingerprint,
            warnings: warnings
        )
    }

    /// Stable SHA-256 of the leaf certificate DER, cached against
    /// `LCCertificateUpdateDate` so signing checks don't re-parse the p12 on
    /// every guest app launch. Used to detect certificate switches and force a
    /// fresh guest signature instead of trusting `checkCodeSignature` alone.
    static func currentHostCertificateFingerprint() -> String? {
        let defaults = UserDefaults.lcShared() ?? LCUtils.appGroupUserDefault
        let updateDate = defaults.object(forKey: "LCCertificateUpdateDate") as? Date
        let cachedDate = defaults.object(forKey: "LCCertFingerprintSourceDate") as? Date
        if let cached = defaults.string(forKey: "LCCertFingerprint"),
           let updateDate, cachedDate == updateDate {
            return cached
        }
        guard let data = LCUtils.certificateData(),
              let password = LCSharedUtils.certificatePassword() else {
            defaults.removeObject(forKey: "LCCertFingerprint")
            defaults.removeObject(forKey: "LCCertFingerprintSourceDate")
            return nil
        }
        let preview = preview(p12Data: data, password: password)
        guard preview.isValid else { return nil }
        defaults.set(preview.fingerprint, forKey: "LCCertFingerprint")
        if let updateDate {
            defaults.set(updateDate, forKey: "LCCertFingerprintSourceDate")
        }
        return preview.fingerprint
    }

    /// Detects the certificate family from Apple's Common Name and profile flags.
    static func kind(fromCommonName cn: String?) -> LCCertificateKind {
        guard let cn else { return .unknown }
        if cn.contains("Enterprise") { return .enterprise }
        if cn.contains("Distribution") {
            return cn.contains("Ad Hoc") ? .adHoc : .appStore
        }
        if cn.contains("Development") || cn.contains("Developer") { return .development }
        return .unknown
    }

    private static func kind(
        fromCommonName cn: String?,
        getTaskAllow: Bool?,
        hasProvisionedDevices: Bool,
        provisionsAllDevices: Bool,
        hasAppStoreReceiptEntitlement: Bool
    ) -> LCCertificateKind {
        if provisionsAllDevices { return .enterprise }
        if getTaskAllow == true { return .development }
        if hasAppStoreReceiptEntitlement { return .appStore }
        if hasProvisionedDevices { return .adHoc }
        return kind(fromCommonName: cn)
    }
}
