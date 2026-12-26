//  LCSelfSignerProfileRefreshPolicy.swift
//  LiveContainerSwiftUI
//
//  Conservative pre-flight and profile replacement checks for fast
//  profile-only refresh. Any refusal falls back to a normal signed install.

import Foundation
import SideSign

enum LCSelfSignerProfileRefreshPolicy {
    /// Pre-flight checks run before fetching a new profile.
    static func preFlightBlock(
        installedVersion: String?,
        ipaVersion: String?,
        isCustomized: Bool,
        hasExtensionOwnedProfiles: Bool
    ) -> String? {
        if isCustomized { return "customized install" }
        if hasExtensionOwnedProfiles { return "extensions have their own profiles" }
        if let installedVersion, !installedVersion.isEmpty,
           let ipaVersion, !ipaVersion.isEmpty,
           LCVersionComparator.isNewer(ipaVersion, build: nil, than: installedVersion, build: nil) {
            return "a newer IPA (\(ipaVersion)) is available than the installed \(installedVersion)"
        }
        return nil
    }

    /// A new profile may replace the installed one only when every entitlement,
    /// certificate, App ID and device entry stays compatible with the signature.
    static func replacementProblem(
        old: SideSign.ProvisioningProfile,
        new: SideSign.ProvisioningProfile,
        udid: String,
        now: Date = Date()
    ) -> String? {
        let oldID = old.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let newID = new.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldID.isEmpty, !newID.isEmpty, !oldID.contains("*"), !newID.contains("*"),
              oldID == newID else { return "the new profile is for another App ID" }
        guard new.expirationDate > now else { return "the new profile has run out already" }
        guard new.expirationDate > old.expirationDate else {
            return "the new profile doesn't last longer than the current one"
        }
        let oldCerts = Set(old.certificates.map(\.serialNumberHex))
        let newCerts = Set(new.certificates.map(\.serialNumberHex))
        guard !oldCerts.isEmpty, oldCerts.isSubset(of: newCerts) else {
            return "the signing certificate has changed"
        }
        let oldEntitlements = old.entitlements
        let newEntitlements = new.entitlements
        for (key, value) in oldEntitlements {
            guard let replacement = newEntitlements[key], valuesEqual(value, replacement) else {
                return "the new profile doesn't grant \(key) as the current one does"
            }
        }
        for key in newEntitlements.keys where oldEntitlements[key] == nil {
            return "the new profile also grants \(key), which the app has to be signed with"
        }
        let normalizedUDID = udid.lowercased()
        guard new.deviceIDs.contains(where: { $0.lowercased() == normalizedUDID }) else {
            return "the new profile doesn't list this device"
        }
        return nil
    }

    private static func valuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        if let a = lhs as? String, let b = rhs as? String { return a == b }
        if let a = lhs as? Bool, let b = rhs as? Bool { return a == b }
        if let a = lhs as? NSNumber, let b = rhs as? NSNumber { return a == b }
        if let a = lhs as? [Any], let b = rhs as? [Any] {
            return a.count == b.count && zip(a, b).allSatisfy(valuesEqual)
        }
        if let a = lhs as? [String: Any], let b = rhs as? [String: Any] {
            guard a.keys == b.keys else { return false }
            return a.allSatisfy { key, value in
                guard let other = b[key] else { return false }
                return valuesEqual(value, other)
            }
        }
        return String(describing: lhs) == String(describing: rhs)
    }
}
