//
//  LCSelfSignerEntitlementsAndPlist.swift
//  LiveContainerSwiftUI
//
//  Info.plist reading/rewriting, LiveContainer bundle detection,
//  and concrete entitlements intersection/merging for SelfSigner.
//

import Foundation
import SideSign

extension LCSelfSignerBundleSigner {

    // MARK: - App Groups Extraction & Resuffixing

    /// Extracts concrete `com.apple.security.application-groups` entries from a Mach-O
    /// executable's embedded XML entitlements blob.
    nonisolated static func extractAppGroups(fromExecutableAt url: URL) -> [String] {
        guard let existing = extractExistingEntitlements(fromMachOAt: url),
              let groups = existing["com.apple.security.application-groups"] as? [String] else {
            return []
        }
        var result: [String] = []
        var seen = Set<String>()
        for group in groups {
            let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("*") else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    /// Re-suffixes known LiveContainer / SideStore / AltStore App Group identifiers
    /// to `teamID` so host shared data survives self-reinstall and cross-team signing.
    nonisolated static func resuffixKnownAppGroup(_ raw: String, teamID: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !teamID.isEmpty else { return trimmed }
        let knownBases = [
            "group.com.SideStore.SideStore",
            "group.com.rileytestut.AltStore",
            "group.com.kdt.livecontainer"
        ]
        for base in knownBases {
            if trimmed.caseInsensitiveCompare(base) == .orderedSame {
                return "\(base).\(teamID)"
            }
            if trimmed.count > base.count + 1 {
                let splitIdx = trimmed.index(trimmed.startIndex, offsetBy: base.count)
                if String(trimmed[..<splitIdx]).caseInsensitiveCompare(base) == .orderedSame,
                   trimmed[splitIdx] == "." {
                    let tail = String(trimmed[trimmed.index(after: splitIdx)...])
                    if !tail.contains(".") {
                        return "\(base).\(teamID)"
                    }
                }
            }
        }
        return trimmed
    }

    // MARK: - Info.plist Reading & Rewriting

    internal static func readInfoPlist(in bundleURL: URL) throws -> [String: Any] {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: plistURL)
        let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = obj as? [String: Any] else {
            throw LCSelfSignerError.invalidIPA("Info.plist at '\(bundleURL.lastPathComponent)' is not a dictionary.")
        }
        return dict
    }

    internal static func writeInfoPlist(_ dict: [String: Any], in bundleURL: URL) throws {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        let existing = try? Data(contentsOf: plistURL)
        let isBinary = existing?.starts(with: Data("bplist00".utf8)) ?? false
        let format: PropertyListSerialization.PropertyListFormat = isBinary ? .binary : .xml
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: format, options: 0)
        try data.write(to: plistURL, options: .atomic)
    }

    internal static func rewriteInfoPlist(
        _ info: inout [String: Any],
        oldBundleID: String,
        newBundleID: String,
        originalMainBundleID: String,
        targetMainBundleID: String,
        isExtension: Bool
    ) -> Bool {
        var changed = false

        if oldBundleID != newBundleID {
            info["CFBundleIdentifier"] = newBundleID
            changed = true
        }

        if let companion = info["WKCompanionAppBundleIdentifier"] as? String,
           companion == originalMainBundleID,
           companion != targetMainBundleID {
            info["WKCompanionAppBundleIdentifier"] = targetMainBundleID
            changed = true
        }

        if let tasks = info["BGTaskSchedulerPermittedIdentifiers"] as? [String],
           oldBundleID != newBundleID {
            let updatedTasks = tasks.map { task -> String in
                if task.hasPrefix(oldBundleID) {
                    return newBundleID + task.dropFirst(oldBundleID.count)
                }
                if task.hasPrefix(originalMainBundleID) {
                    return targetMainBundleID + task.dropFirst(originalMainBundleID.count)
                }
                return task
            }
            if updatedTasks != tasks {
                info["BGTaskSchedulerPermittedIdentifiers"] = updatedTasks
                changed = true
            }
        }

        if let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]],
           originalMainBundleID != targetMainBundleID {
            var updatedTypes = urlTypes
            var urlChanged = false
            for idx in updatedTypes.indices {
                if let schemes = updatedTypes[idx]["CFBundleURLSchemes"] as? [String] {
                    let rewritten = schemes.map { scheme -> String in
                        if scheme == originalMainBundleID {
                            return targetMainBundleID
                        }
                        return scheme
                    }
                    if rewritten != schemes {
                        updatedTypes[idx]["CFBundleURLSchemes"] = rewritten
                        urlChanged = true
                    }
                }
            }
            if urlChanged {
                info["CFBundleURLTypes"] = updatedTypes
                changed = true
            }
        }

        if isExtension,
           var nsExtension = info["NSExtension"] as? [String: Any],
           originalMainBundleID != targetMainBundleID {
            var extChanged = false
            if let fileProviderGroup = nsExtension["NSExtensionFileProviderDocumentGroup"] as? String,
               fileProviderGroup.contains(originalMainBundleID) {
                nsExtension["NSExtensionFileProviderDocumentGroup"] = fileProviderGroup.replacingOccurrences(
                    of: originalMainBundleID,
                    with: targetMainBundleID
                )
                extChanged = true
            }
            if var attrs = nsExtension["NSExtensionAttributes"] as? [String: Any] {
                if let hostID = attrs["WKAppBundleIdentifier"] as? String,
                   hostID.hasPrefix(originalMainBundleID) {
                    attrs["WKAppBundleIdentifier"] = targetMainBundleID + hostID.dropFirst(originalMainBundleID.count)
                    nsExtension["NSExtensionAttributes"] = attrs
                    extChanged = true
                }
            }
            if extChanged {
                info["NSExtension"] = nsExtension
                changed = true
            }
        }

        return changed
    }

    // MARK: - LiveContainer Detection & Entitlements Merging

    internal static func detectLiveContainer(
        mainBundleID: String,
        displayName: String,
        extensions: [(relativePath: String, bundleID: String)]
    ) -> Bool {
        if mainBundleID.lowercased().contains("livecontainer") { return true }
        if displayName.lowercased().contains("livecontainer") { return true }
        return extensions.contains {
            $0.relativePath.lowercased().contains("liveprocess")
            || $0.bundleID.lowercased().contains("liveprocess")
        }
    }

    internal static func computeTargetExtensionBundleID(
        originalMainID: String,
        targetMainID: String,
        originalExtID: String,
        fallbackName: String
    ) -> String {
        if originalExtID.hasPrefix(originalMainID + ".") {
            let suffix = String(originalExtID.dropFirst(originalMainID.count + 1))
            return "\(targetMainID).\(suffix)"
        }
        let tail = originalExtID.split(separator: ".").last.map(String.init) ?? fallbackName
        let cleanTail = tail.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return "\(targetMainID).\(cleanTail.isEmpty ? "extension" : cleanTail)"
    }

    internal static func buildEntitlements(
        profile: SideSign.ProvisioningProfile,
        existingBinaryEntitlements: [String: Any]?,
        teamID: String,
        bundleID: String,
        appGroups: [String],
        isLiveContainerMain: Bool,
        isLiveProcessExtension: Bool
    ) -> [String: Any] {
        var entitlements: [String: Any] = [:]

        // Keys handled explicitly below so we never emit wildcards or stale team-prefixed values.
        let explicitlyManagedKeys: Set<String> = [
            "application-identifier",
            "com.apple.developer.team-identifier",
            "get-task-allow",
            "keychain-access-groups",
            "com.apple.security.application-groups"
        ]

        // 1. Intersect concrete scalar/boolean/non-wildcard entitlements present in BOTH
        //    existingBinaryEntitlements and profile.entitlements. Never copy wildcard values
        //    from profile.entitlements (which causes installd 0xe8008016 on Paid teams).
        if let existingBinaryEntitlements {
            for (key, existingValue) in existingBinaryEntitlements {
                if explicitlyManagedKeys.contains(key) { continue }
                guard let profileValue = profile.entitlements[key] else { continue }
                if let intersected = intersectEntitlementValue(existing: existingValue, authorizedBy: profileValue),
                   !containsWildcard(intersected) {
                    entitlements[key] = intersected
                }
            }
        }

        // Preserve increased-memory-limit when explicitly authorized by both binary and profile.
        let increasedMemoryKey = "com.apple.developer.kernel.increased-memory-limit"
        if isBooleanTrue(existingBinaryEntitlements?[increasedMemoryKey])
            && isBooleanTrue(profile.entitlements[increasedMemoryKey]) {
            entitlements[increasedMemoryKey] = true
        }

        // 2. Always set concrete application-identifier, team-identifier, and get-task-allow.
        entitlements["application-identifier"] = "\(teamID).\(bundleID)"
        entitlements["com.apple.developer.team-identifier"] = teamID
        if isBooleanTrue(profile.entitlements["get-task-allow"]) {
            entitlements["get-task-allow"] = true
        } else if profile.entitlements["get-task-allow"] != nil {
            entitlements["get-task-allow"] = false
        }

        // 3. Concrete com.apple.security.application-groups (only when authorized by profile).
        let profileAppGroupPatterns = stringPatterns(from: profile.entitlements["com.apple.security.application-groups"])
        if !profileAppGroupPatterns.isEmpty {
            var resolvedAppGroups: [String] = []
            var seenAppGroups = Set<String>()

            func addConcreteAppGroupIfAuthorized(_ raw: String) {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.contains("*") else { return }
                if profileAppGroupPatterns.contains(where: { string(trimmed, matchesProfilePattern: $0) }) {
                    if seenAppGroups.insert(trimmed).inserted {
                        resolvedAppGroups.append(trimmed)
                    }
                }
            }

            // First add explicitly requested app groups (re-suffixed for known prefixes).
            for group in appGroups {
                let resuffixed = resuffixKnownAppGroup(group, teamID: teamID)
                addConcreteAppGroupIfAuthorized(resuffixed)
                if resuffixed != group {
                    addConcreteAppGroupIfAuthorized(group)
                }
            }

            // Always union concrete existing binary app groups so host App Group data is preserved.
            if let existingGroups = existingBinaryEntitlements?["com.apple.security.application-groups"] as? [String] {
                for group in existingGroups {
                    let trimmed = group.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !trimmed.contains("*") else { continue }
                    let resuffixed = resuffixKnownAppGroup(trimmed, teamID: teamID)
                    if resuffixed != trimmed {
                        addConcreteAppGroupIfAuthorized(resuffixed)
                    } else if profileAppGroupPatterns.contains(where: { string(trimmed, matchesProfilePattern: $0) }) {
                        addConcreteAppGroupIfAuthorized(trimmed)
                    } else {
                        addConcreteAppGroupIfAuthorized("\(trimmed).\(teamID)")
                    }
                }
            }

            if isLiveContainerMain || isLiveProcessExtension {
                for pattern in profileAppGroupPatterns where !pattern.contains("*") {
                    addConcreteAppGroupIfAuthorized(pattern)
                }
            }

            if !resolvedAppGroups.isEmpty {
                entitlements["com.apple.security.application-groups"] = resolvedAppGroups
            }
        }

        // 4. Concrete keychain-access-groups (never emit wildcards; never grant .host to LiveProcess).
        let profileKeychainPatterns = stringPatterns(from: profile.entitlements["keychain-access-groups"])
        var keychainGroups: [String] = []
        var seenGroups = Set<String>()

        func addKeychainGroup(_ rawGroup: String) {
            let trimmed = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("*") else { return }
            let reprefixed = reprefixKeychainGroup(trimmed, teamID: teamID)
            guard !reprefixed.contains("*") else { return }
            if isLiveProcessExtension && reprefixed.hasSuffix(".com.kdt.livecontainer.host") {
                return
            }
            if !profileKeychainPatterns.isEmpty,
               !profileKeychainPatterns.contains(where: { string(reprefixed, matchesProfilePattern: $0) }) {
                return
            }
            if seenGroups.insert(reprefixed).inserted {
                keychainGroups.append(reprefixed)
            }
        }

        if let existingGroups = existingBinaryEntitlements?["keychain-access-groups"] as? [String] {
            for group in existingGroups {
                addKeychainGroup(group)
            }
        }

        for pattern in profileKeychainPatterns where !pattern.contains("*") {
            addKeychainGroup(pattern)
        }

        // Explicitly inject LiveContainer's 129 (host + 128 shared) or LiveProcess's 128 shared groups.
        if isLiveContainerMain {
            addKeychainGroup("\(teamID).com.kdt.livecontainer.host")
        }
        if isLiveContainerMain || isLiveProcessExtension {
            addKeychainGroup("\(teamID).com.kdt.livecontainer.shared")
            for idx in 1...127 {
                addKeychainGroup("\(teamID).com.kdt.livecontainer.shared.\(idx)")
            }
        }

        if keychainGroups.isEmpty && (profile.entitlements["keychain-access-groups"] != nil || isLiveContainerMain || isLiveProcessExtension) {
            addKeychainGroup("\(teamID).\(bundleID)")
        }
        if isLiveProcessExtension {
            keychainGroups.removeAll { $0.hasSuffix(".com.kdt.livecontainer.host") }
        }
        if !keychainGroups.isEmpty {
            entitlements["keychain-access-groups"] = keychainGroups
        }

        return entitlements
    }

    private static func isBooleanTrue(_ value: Any?) -> Bool {
        guard let value else { return false }
        let obj: AnyObject = value as AnyObject
        guard CFGetTypeID(obj) == CFBooleanGetTypeID() else { return false }
        return (value as? Bool) ?? false
    }

    private static func stringPatterns(from value: Any?) -> [String] {
        if let arr = value as? [String] {
            return arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        return []
    }

    private static func containsWildcard(_ value: Any) -> Bool {
        if let str = value as? String {
            return str.contains("*")
        }
        if let arr = value as? [Any] {
            return arr.contains { containsWildcard($0) }
        }
        if let dict = value as? [String: Any] {
            return dict.values.contains { containsWildcard($0) }
        }
        return false
    }

    private static func string(_ candidate: String, matchesProfilePattern pattern: String) -> Bool {
        guard !candidate.isEmpty, !candidate.contains("*") else { return false }
        if pattern == "*" {
            return true
        }
        if !pattern.contains("*") {
            return candidate == pattern
        }
        if pattern.hasSuffix("*") && !pattern.dropLast().contains("*") {
            return candidate.hasPrefix(String(pattern.dropLast()))
        }
        if pattern.hasPrefix("*") && !pattern.dropFirst().contains("*") {
            return candidate.hasSuffix(String(pattern.dropFirst()))
        }
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        var cursor = candidate.startIndex
        for (idx, part) in parts.enumerated() {
            if part.isEmpty { continue }
            if idx == 0 {
                guard candidate.hasPrefix(part) else { return false }
                cursor = candidate.index(candidate.startIndex, offsetBy: part.count)
            } else if idx == parts.count - 1 {
                guard candidate[cursor...].hasSuffix(part) else { return false }
            } else {
                guard let range = candidate.range(of: part, range: cursor..<candidate.endIndex) else {
                    return false
                }
                cursor = range.upperBound
            }
        }
        return true
    }

    private static func intersectEntitlementValue(existing: Any, authorizedBy profileValue: Any) -> Any? {
        let existingObj: AnyObject = existing as AnyObject
        let profileObj: AnyObject = profileValue as AnyObject

        if CFGetTypeID(existingObj) == CFBooleanGetTypeID() {
            guard CFGetTypeID(profileObj) == CFBooleanGetTypeID() else { return nil }
            let existingBool = (existing as? Bool) ?? false
            let profileBool = (profileValue as? Bool) ?? false
            if existingBool {
                return profileBool ? true : nil
            }
            return false
        }

        if let existingStr = existing as? String {
            guard !existingStr.isEmpty, !existingStr.contains("*") else { return nil }
            let patterns = stringPatterns(from: profileValue)
            return patterns.contains(where: { string(existingStr, matchesProfilePattern: $0) }) ? existingStr : nil
        }

        if let existingArr = existing as? [String] {
            let patterns = stringPatterns(from: profileValue)
            guard !patterns.isEmpty else { return nil }
            var kept: [String] = []
            var seen = Set<String>()
            for item in existingArr {
                let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !trimmed.contains("*") else { continue }
                if patterns.contains(where: { string(trimmed, matchesProfilePattern: $0) }),
                   seen.insert(trimmed).inserted {
                    kept.append(trimmed)
                }
            }
            return kept.isEmpty ? nil : kept
        }

        if let existingNum = existing as? NSNumber,
           CFGetTypeID(profileObj) != CFBooleanGetTypeID(),
           let profileNum = profileValue as? NSNumber {
            return existingNum == profileNum ? existingNum : nil
        }

        if let existingDict = existing as? [String: Any],
           let profileDict = profileValue as? [String: Any] {
            var merged: [String: Any] = [:]
            for (k, v) in existingDict {
                if let pv = profileDict[k],
                   let intersected = intersectEntitlementValue(existing: v, authorizedBy: pv) {
                    merged[k] = intersected
                }
            }
            return merged.isEmpty ? nil : merged
        }

        return nil
    }

    private static func reprefixKeychainGroup(_ raw: String, teamID: String) -> String {
        if raw.hasPrefix("$(AppIdentifierPrefix)") {
            return "\(teamID).\(raw.dropFirst("$(AppIdentifierPrefix)".count))"
        }
        if let dotIndex = raw.firstIndex(of: ".") {
            let prefix = String(raw[..<dotIndex])
            let suffix = String(raw[raw.index(after: dotIndex)...])
            // Apple Team IDs are 10 uppercase alphanumeric characters.
            if prefix.count == 10 && prefix.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber) }) {
                return "\(teamID).\(suffix)"
            }
        }
        if raw.hasPrefix("\(teamID).") {
            return raw
        }
        return "\(teamID).\(raw)"
    }

    internal static func extractExistingEntitlements(fromMachOAt url: URL) -> [String: Any]? {
        guard let xmlData = MachOSigner.extractXMLEntitlements(at: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil)) as? [String: Any]
    }

    internal static func fixupARM64eSliceIfNeeded(at url: URL) {
        url.withUnsafeFileSystemRepresentation { cPath in
            if let cPath {
                _ = LCPatchMachOFixupARM64eSlice(cPath)
            }
        }
    }
}
