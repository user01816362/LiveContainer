//
//  LCSelfSignerBundleSigner.swift
//  LiveContainerSwiftUI
//
//  Self-contained native Swift 6 Mach-O, .app/.appex bundle, and .ipa code signer.
//  Generates Apple-compliant CodeDirectory v0x20400, Slot 2 Designated Requirements,
//  Slot 5 XML Entitlements, Slot 7 CoreEntitlements DER (0x70 / 0xB0),
//  _CodeSignature/CodeResources, and CMS SignedData with WWDR G3 chain.
//

import Foundation
import CryptoKit
import Security
import SideSign

struct LCSignedBundleResult: Sendable {
    let signedIPAURL: URL
    let mainBundleID: String
    let displayName: String
    let version: String
    let extensions: [LCSignedExtensionRecord]
    let profileUUID: String
    let expirationDate: Date
}

struct LCSelfSignerBundleSigner: Sendable {

    // MARK: - Public API

    static func inspectIPA(
        at ipaURL: URL
    ) throws -> (
        displayName: String,
        originalBundleID: String,
        version: String,
        extensionBundleIDs: [(relativePath: String, bundleID: String)],
        isLiveContainer: Bool,
        existingAppGroups: [String]
    ) {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("lc-inspect-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        try extractIPA(at: ipaURL, to: workDir)
        let appURL = try locateMainAppBundle(in: workDir)
        let mainInfo = try readInfoPlist(in: appURL)

        guard let originalBundleID = mainInfo["CFBundleIdentifier"] as? String, !originalBundleID.isEmpty else {
            throw LCSelfSignerError.invalidIPA("Main app Info.plist is missing CFBundleIdentifier.")
        }

        let displayName = (mainInfo["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (mainInfo["CFBundleName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (mainInfo["CFBundleExecutable"] as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        let version = (mainInfo["CFBundleShortVersionString"] as? String)
            ?? (mainInfo["CFBundleVersion"] as? String)
            ?? "1.0"

        let discoveredExtensions = discoverExtensionBundles(in: appURL, excludeWatch: true)
        let extensionTuples: [(relativePath: String, bundleID: String)] = discoveredExtensions.compactMap { extURL in
            guard let relPath = relativePath(of: extURL, inside: appURL),
                  let info = try? readInfoPlist(in: extURL),
                  let bundleID = info["CFBundleIdentifier"] as? String,
                  !bundleID.isEmpty else {
                return nil
            }
            return (relativePath: relPath, bundleID: bundleID)
        }.sorted { $0.relativePath < $1.relativePath }

        let isLiveContainer = detectLiveContainer(
            mainBundleID: originalBundleID,
            displayName: displayName,
            extensions: extensionTuples
        )

        let existingAppGroups: [String]
        if let mainExecName = mainInfo["CFBundleExecutable"] as? String, !mainExecName.isEmpty {
            existingAppGroups = extractAppGroups(fromExecutableAt: appURL.appendingPathComponent(mainExecName))
        } else {
            existingAppGroups = []
        }

        return (
            displayName: displayName,
            originalBundleID: originalBundleID,
            version: version,
            extensionBundleIDs: extensionTuples,
            isLiveContainer: isLiveContainer,
            existingAppGroups: existingAppGroups
        )
    }

    /// Extracts the leaf signer certificate serial number (uppercase hex, matching
    /// `SecCertificateCopySerialNumberData` / `LCSignerCertificateRecord.serialNumber`)
    /// directly from a Mach-O executable's `LC_CODE_SIGNATURE` CMS SignedData blob.
    nonisolated static func extractLeafCertificateSerial(fromExecutableAt url: URL) -> String? {
        guard let cmsData = MachOSigner.extractCMSSignature(at: url) else {
            return nil
        }
        return DERCodec.extractLeafCertificateSerial(fromCMS: cmsData)
    }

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

    static func signIPA(
        at sourceIPAURL: URL,
        outputIPAURL: URL,
        p12Data: Data,
        p12Password: String,
        teamID: String,
        mainProfile: SideSign.ProvisioningProfile,
        extensionProfiles: [String: SideSign.ProvisioningProfile],
        targetMainBundleID: String,
        stripWatchApps: Bool,
        appGroups: [String] = []
    ) throws -> LCSignedBundleResult {
        let identity = try SigningIdentity.load(p12Data: p12Data, password: p12Password, teamID: teamID)

        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("lc-sign-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        try extractIPA(at: sourceIPAURL, to: workDir)
        let appURL = try locateMainAppBundle(in: workDir)

        // 1. Clean up Watch apps (if requested), __MACOSX leftovers, and AppleDouble ._* files.
        try cleanWorkspace(workDir: workDir, appURL: appURL, stripWatchApps: stripWatchApps)

        // 2. Read original main bundle metadata.
        var mainInfo = try readInfoPlist(in: appURL)
        guard let originalMainBundleID = mainInfo["CFBundleIdentifier"] as? String, !originalMainBundleID.isEmpty else {
            throw LCSelfSignerError.invalidIPA("Main app Info.plist is missing CFBundleIdentifier.")
        }
        guard let mainExecutableName = mainInfo["CFBundleExecutable"] as? String, !mainExecutableName.isEmpty else {
            throw LCSelfSignerError.invalidIPA("Main app Info.plist is missing CFBundleExecutable.")
        }

        let displayName = (mainInfo["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (mainInfo["CFBundleName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? mainExecutableName
        let version = (mainInfo["CFBundleShortVersionString"] as? String)
            ?? (mainInfo["CFBundleVersion"] as? String)
            ?? "1.0"

        // 3. Discover all nested bundles (.app, PlugIns/*.appex, Extensions/*.appex, *.framework).
        var allBundles = try discoverAllBundles(in: appURL)
        let extTuplesForDetection: [(relativePath: String, bundleID: String)] = allBundles
            .filter { $0.kind == .appExtension }
            .map { ($0.relativePath, $0.originalBundleID) }
        let isLiveContainerApp = detectLiveContainer(
            mainBundleID: originalMainBundleID,
            displayName: displayName,
            extensions: extTuplesForDetection
        )

        // 4. Assign target bundle IDs & provisioning profiles for main app and every extension.
        var bundleTargets: [String: BundleSigningPlan] = [:]
        var signedExtensions: [LCSignedExtensionRecord] = []

        for idx in allBundles.indices {
            var bundle = allBundles[idx]
            switch bundle.kind {
            case .mainApp:
                bundle.targetBundleID = targetMainBundleID
                let mainExecURL = bundle.url.appendingPathComponent(bundle.executableName)
                let existingEnts = extractExistingEntitlements(fromMachOAt: mainExecURL)
                let mergedEnts = buildEntitlements(
                    profile: mainProfile,
                    existingBinaryEntitlements: existingEnts,
                    teamID: identity.teamID,
                    bundleID: targetMainBundleID,
                    appGroups: appGroups,
                    isLiveContainerMain: isLiveContainerApp,
                    isLiveProcessExtension: false
                )
                bundleTargets[bundle.relativePath] = BundleSigningPlan(
                    bundleID: targetMainBundleID,
                    profile: mainProfile,
                    entitlements: mergedEnts
                )
                allBundles[idx] = bundle

            case .appExtension:
                let computedTargetExtID = computeTargetExtensionBundleID(
                    originalMainID: originalMainBundleID,
                    targetMainID: targetMainBundleID,
                    originalExtID: bundle.originalBundleID,
                    fallbackName: bundle.url.deletingPathExtension().lastPathComponent
                )
                let matchedProfile = extensionProfiles[bundle.relativePath]
                    ?? extensionProfiles[bundle.originalBundleID]
                    ?? extensionProfiles[computedTargetExtID]
                guard let extProfile = matchedProfile else {
                    throw LCSelfSignerError.signingFailed(
                        "Missing provisioning profile for app extension '\(bundle.relativePath)' (\(bundle.originalBundleID))."
                    )
                }

                let resolvedExtBundleID: String
                if !extProfile.bundleIdentifier.isEmpty && !extProfile.bundleIdentifier.contains("*") {
                    resolvedExtBundleID = extProfile.bundleIdentifier
                } else {
                    resolvedExtBundleID = computedTargetExtID
                }

                bundle.targetBundleID = resolvedExtBundleID
                let isLiveProcess = isLiveContainerApp && (
                    bundle.relativePath.lowercased().contains("liveprocess")
                    || bundle.originalBundleID.lowercased().contains("liveprocess")
                )
                let extExecURL = bundle.url.appendingPathComponent(bundle.executableName)
                let existingEnts = extractExistingEntitlements(fromMachOAt: extExecURL)
                let mergedEnts = buildEntitlements(
                    profile: extProfile,
                    existingBinaryEntitlements: existingEnts,
                    teamID: identity.teamID,
                    bundleID: resolvedExtBundleID,
                    appGroups: appGroups,
                    isLiveContainerMain: false,
                    isLiveProcessExtension: isLiveProcess
                )
                bundleTargets[bundle.relativePath] = BundleSigningPlan(
                    bundleID: resolvedExtBundleID,
                    profile: extProfile,
                    entitlements: mergedEnts
                )
                signedExtensions.append(
                    LCSignedExtensionRecord(
                        relativePath: bundle.relativePath,
                        originalBundleID: bundle.originalBundleID,
                        signedBundleID: resolvedExtBundleID,
                        profileUUID: extProfile.uuid.uuidString
                    )
                )
                allBundles[idx] = bundle

            case .framework:
                bundle.targetBundleID = bundle.originalBundleID
                allBundles[idx] = bundle
            }
        }

        // 5. Rewrite Info.plist files before sealing/signing (parents seal children).
        for bundle in allBundles {
            if bundle.kind == .framework { continue }
            var plist = try readInfoPlist(in: bundle.url)
            let changed = rewriteInfoPlist(
                &plist,
                oldBundleID: bundle.originalBundleID,
                newBundleID: bundle.targetBundleID,
                originalMainBundleID: originalMainBundleID,
                targetMainBundleID: targetMainBundleID,
                isExtension: bundle.kind == .appExtension
            )
            if changed {
                try writeInfoPlist(plist, in: bundle.url)
                if bundle.kind == .mainApp {
                    mainInfo = plist
                }
            }
        }

        // 6. Sign bottom-up (deepest nested bundles first so parent CodeResources seals signed children).
        let sortedBundles = allBundles.sorted { lhs, rhs in
            if lhs.depth != rhs.depth { return lhs.depth > rhs.depth }
            return lhs.relativePath < rhs.relativePath
        }
        let allBundlePaths = allBundles.map { $0.url.standardizedFileURL.path }

        for bundle in sortedBundles {
            try autoreleasepool {
                let plan = bundleTargets[bundle.relativePath]

                // Write embedded.mobileprovision into main app and every extension.
                if let profile = plan?.profile {
                    let provURL = bundle.url.appendingPathComponent("embedded.mobileprovision")
                    try profile.data.write(to: provURL, options: .atomic)
                }

                // Sign all loose Mach-O binaries (dylibs / helpers) directly owned by this bundle.
                let looseMachOs = findLooseMachOFiles(
                    in: bundle,
                    allBundlePaths: allBundlePaths
                )
                for machOURL in looseMachOs {
                    try autoreleasepool {
                        fixupARM64eSliceIfNeeded(at: machOURL)
                        let filename = machOURL.lastPathComponent
                        let uuid = MachOSigner.machOUUID(at: machOURL)
                        let ident = uuid.map { "\(filename)-\($0)" } ?? filename
                        let target = MachOSignTarget(
                            identifier: ident,
                            entitlements: nil,
                            infoPlistData: nil,
                            codeResourcesData: nil
                        )
                        try MachOSigner.signMachO(at: machOURL, target: target, identity: identity)
                    }
                }

                // Build and write _CodeSignature/CodeResources for this bundle.
                let codeResourcesData = try buildCodeResources(
                    forBundleAt: bundle.url,
                    mainExecutableRelativePath: bundle.executableName
                )
                let codeSigDir = bundle.url.appendingPathComponent("_CodeSignature", isDirectory: true)
                try fm.createDirectory(at: codeSigDir, withIntermediateDirectories: true)
                let codeResourcesURL = codeSigDir.appendingPathComponent("CodeResources")
                try codeResourcesData.write(to: codeResourcesURL, options: .atomic)

                // Sign the bundle's main executable sealing Info.plist, CodeResources, and Entitlements.
                let execURL = bundle.url.appendingPathComponent(bundle.executableName)
                guard fm.fileExists(atPath: execURL.path) else {
                    throw LCSelfSignerError.signingFailed("Executable missing at '\(bundle.relativePath)/\(bundle.executableName)'.")
                }

                if bundle.kind == .framework {
                    fixupARM64eSliceIfNeeded(at: execURL)
                }

                let infoPlistData = try Data(contentsOf: bundle.url.appendingPathComponent("Info.plist"))
                let execTarget = MachOSignTarget(
                    identifier: bundle.targetBundleID,
                    entitlements: plan?.entitlements,
                    infoPlistData: infoPlistData,
                    codeResourcesData: codeResourcesData
                )
                try MachOSigner.signMachO(at: execURL, target: execTarget, identity: identity)

                // Self-verify Info.plist (Slot 1) and CodeResources (Slot 3) digests from disk.
                try MachOSigner.verifySealedSlots(
                    at: execURL,
                    expectedInfoPlist: infoPlistData,
                    expectedCodeResources: codeResourcesData,
                    bundleLabel: bundle.relativePath.isEmpty ? bundle.url.lastPathComponent : bundle.relativePath
                )
            }
        }

        // 7. Repack signed Payload/<App>.app into outputIPAURL.
        let outputDir = outputIPAURL.deletingLastPathComponent()
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: outputIPAURL.path) {
            try fm.removeItem(at: outputIPAURL)
        }

        let mappings: [[String: Any]] = [
            [
                "sourcePath": appURL.path,
                "archivePrefix": "Payload/\(appURL.lastPathComponent)",
                "excludedNames": [".DS_Store"]
            ]
        ]
        if let zipError = LCCreateZipArchive(outputIPAURL.path, mappings) {
            throw LCSelfSignerError.signingFailed("Failed to package signed IPA: \(zipError)")
        }

        let finalDisplayName = (mainInfo["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? displayName

        return LCSignedBundleResult(
            signedIPAURL: outputIPAURL,
            mainBundleID: targetMainBundleID,
            displayName: finalDisplayName,
            version: version,
            extensions: signedExtensions.sorted { $0.relativePath < $1.relativePath },
            profileUUID: mainProfile.uuid.uuidString,
            expirationDate: mainProfile.expirationDate
        )
    }

    // MARK: - Archive & Bundle Discovery

    private enum DiscoveredBundleKind {
        case mainApp
        case appExtension
        case framework
    }

    private struct DiscoveredBundle {
        let url: URL
        let relativePath: String // "" for mainApp
        let kind: DiscoveredBundleKind
        let depth: Int
        let originalBundleID: String
        var targetBundleID: String
        let executableName: String
    }

    private struct BundleSigningPlan {
        let bundleID: String
        let profile: SideSign.ProvisioningProfile
        let entitlements: [String: Any]
    }

    private static func extractIPA(at ipaURL: URL, to destination: URL) throws {
        let options: LCArchiveExtractOptions = [
            .skipUnsafeLinks,
            .stripLeadingSlashes,
            .normalizePermissions
        ]
        if let err = LCExtractArchiveAtPath(ipaURL.path, destination.path, options, nil) {
            throw LCSelfSignerError.invalidIPA("Could not extract IPA: \(err)")
        }
    }

    private static func locateMainAppBundle(in extractedRoot: URL) throws -> URL {
        let fm = FileManager.default
        let payloadDir = extractedRoot.appendingPathComponent("Payload", isDirectory: true)
        guard fm.fileExists(atPath: payloadDir.path),
              let entries = try? fm.contentsOfDirectory(at: payloadDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            throw LCSelfSignerError.invalidIPA("IPA does not contain a Payload/ directory.")
        }

        if let appURL = entries.first(where: { $0.pathExtension.lowercased() == "app" }) {
            return appURL
        }
        throw LCSelfSignerError.invalidIPA("IPA Payload/ directory does not contain an .app bundle.")
    }

    private static func cleanWorkspace(workDir: URL, appURL: URL, stripWatchApps: Bool) throws {
        let fm = FileManager.default

        // Remove __MACOSX metadata directory if extracted.
        let macOSXDir = workDir.appendingPathComponent("__MACOSX", isDirectory: true)
        if fm.fileExists(atPath: macOSXDir.path) {
            try? fm.removeItem(at: macOSXDir)
        }

        // Strip Watch/ companion app when requested (avoids installd WKCompanionAppBundleIdentifier failure).
        if stripWatchApps {
            let watchDir = appURL.appendingPathComponent("Watch", isDirectory: true)
            if fm.fileExists(atPath: watchDir.path) {
                try? fm.removeItem(at: watchDir)
            }
            let watchPlaceholder = appURL.appendingPathComponent("com.apple.WatchPlaceholder", isDirectory: true)
            if fm.fileExists(atPath: watchPlaceholder.path) {
                try? fm.removeItem(at: watchPlaceholder)
            }
        }

        // Remove any AppleDouble (._*) files or nested __MACOSX folders inside the app bundle.
        if let enumerator = fm.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: []
        ) {
            var toRemove: [URL] = []
            while let item = enumerator.nextObject() as? URL {
                let name = item.lastPathComponent
                if name == "__MACOSX" || name == ".DS_Store" {
                    toRemove.append(item)
                    enumerator.skipDescendants()
                } else if name.hasPrefix("._") {
                    toRemove.append(item)
                }
            }
            for url in toRemove {
                try? fm.removeItem(at: url)
            }
        }
    }

    private static func discoverExtensionBundles(in appURL: URL, excludeWatch: Bool) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var result: [URL] = []
        while let url = enumerator.nextObject() as? URL {
            let name = url.lastPathComponent
            if excludeWatch && (name == "Watch" || name == "com.apple.WatchPlaceholder") {
                enumerator.skipDescendants()
                continue
            }
            if url.pathExtension.lowercased() == "appex" {
                let infoURL = url.appendingPathComponent("Info.plist")
                if fm.fileExists(atPath: infoURL.path) {
                    result.append(url)
                }
            }
        }
        return result
    }

    private static func discoverAllBundles(in appURL: URL) throws -> [DiscoveredBundle] {
        let fm = FileManager.default
        var bundles: [DiscoveredBundle] = []

        let mainInfo = try readInfoPlist(in: appURL)
        guard let mainID = mainInfo["CFBundleIdentifier"] as? String, !mainID.isEmpty,
              let mainExec = mainInfo["CFBundleExecutable"] as? String, !mainExec.isEmpty else {
            throw LCSelfSignerError.invalidIPA("Main app Info.plist is missing CFBundleIdentifier or CFBundleExecutable.")
        }

        bundles.append(
            DiscoveredBundle(
                url: appURL.standardizedFileURL,
                relativePath: "",
                kind: .mainApp,
                depth: 0,
                originalBundleID: mainID,
                targetBundleID: mainID,
                executableName: mainExec
            )
        )

        guard let enumerator = fm.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return bundles
        }

        while let url = enumerator.nextObject() as? URL {
            let ext = url.pathExtension.lowercased()
            let kind: DiscoveredBundleKind
            if ext == "appex" {
                kind = .appExtension
            } else if ext == "framework" {
                kind = .framework
            } else {
                continue
            }

            guard let info = try? readInfoPlist(in: url),
                  let execName = info["CFBundleExecutable"] as? String,
                  !execName.isEmpty else {
                continue
            }
            let execPath = url.appendingPathComponent(execName).path
            guard fm.fileExists(atPath: execPath) else { continue }

            let bundleID = (info["CFBundleIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? url.deletingPathExtension().lastPathComponent
            let rel = relativePath(of: url, inside: appURL) ?? url.lastPathComponent
            let depth = rel.split(separator: "/").count

            bundles.append(
                DiscoveredBundle(
                    url: url.standardizedFileURL,
                    relativePath: rel,
                    kind: kind,
                    depth: depth,
                    originalBundleID: bundleID,
                    targetBundleID: bundleID,
                    executableName: execName
                )
            )
        }

        return bundles
    }

    private static func findLooseMachOFiles(
        in bundle: DiscoveredBundle,
        allBundlePaths: [String]
    ) -> [URL] {
        let fm = FileManager.default
        let bundlePath = bundle.url.standardizedFileURL.path
        let mainExecPath = bundle.url.appendingPathComponent(bundle.executableName).standardizedFileURL.path
        let childBundlePrefixes = allBundlePaths
            .filter { $0 != bundlePath && $0.hasPrefix(bundlePath + "/") }
            .map { $0 + "/" }

        guard let enumerator = fm.enumerator(
            at: bundle.url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let skipExtensions: Set<String> = [
            "png", "jpg", "jpeg", "webp", "gif", "svg", "car", "nib",
            "storyboardc", "strings", "stringsdict", "plist", "json", "xml",
            "html", "css", "js", "ttf", "otf", "woff", "woff2", "mp3",
            "mp4", "m4a", "wav", "caf", "aac", "mov", "pdf", "txt", "md",
            "lproj", "momd", "mom", "omo", "mlmodelc", "metallib", "icns",
            "ico", "db", "sqlite", "gz", "zip", "mobileprovision", "cer", "der"
        ]

        var machOs: [URL] = []
        while let url = enumerator.nextObject() as? URL {
            let stdPath = url.standardizedFileURL.path
            if stdPath == mainExecPath { continue }
            if stdPath.contains("/_CodeSignature/") || url.lastPathComponent == "_CodeSignature" {
                enumerator.skipDescendants()
                continue
            }
            if childBundlePrefixes.contains(where: { stdPath.hasPrefix($0) || (stdPath + "/") == $0 }) {
                enumerator.skipDescendants()
                continue
            }

            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else { continue }
            if let size = values?.fileSize, size < 32 { continue }

            let fileExt = url.pathExtension.lowercased()
            if !fileExt.isEmpty && skipExtensions.contains(fileExt) { continue }

            if MachOSigner.isSignableMachOFile(at: url) {
                machOs.append(url)
            }
        }

        return machOs.sorted { $0.path < $1.path }
    }

    private static func relativePath(of child: URL, inside parent: URL) -> String? {
        let parentPath = parent.standardizedFileURL.path
        let childPath = child.standardizedFileURL.path
        let prefix = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
        guard childPath.hasPrefix(prefix) else { return nil }
        return String(childPath.dropFirst(prefix.count))
    }

    // MARK: - Info.plist Reading & Rewriting

    private static func readInfoPlist(in bundleURL: URL) throws -> [String: Any] {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: plistURL)
        let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = obj as? [String: Any] else {
            throw LCSelfSignerError.invalidIPA("Info.plist at '\(bundleURL.lastPathComponent)' is not a dictionary.")
        }
        return dict
    }

    private static func writeInfoPlist(_ dict: [String: Any], in bundleURL: URL) throws {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        let existing = try? Data(contentsOf: plistURL)
        let isBinary = existing?.starts(with: Data("bplist00".utf8)) ?? false
        let format: PropertyListSerialization.PropertyListFormat = isBinary ? .binary : .xml
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: format, options: 0)
        try data.write(to: plistURL, options: .atomic)
    }

    private static func rewriteInfoPlist(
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

    private static func detectLiveContainer(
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

    private static func computeTargetExtensionBundleID(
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

    private static func buildEntitlements(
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

    private static func extractExistingEntitlements(fromMachOAt url: URL) -> [String: Any]? {
        guard let xmlData = MachOSigner.extractXMLEntitlements(at: url) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil)) as? [String: Any]
    }

    private static func fixupARM64eSliceIfNeeded(at url: URL) {
        url.withUnsafeFileSystemRepresentation { cPath in
            if let cPath {
                _ = LCPatchMachOFixupARM64eSlice(cPath)
            }
        }
    }

    // MARK: - CodeResources Builder

    private static func buildCodeResources(
        forBundleAt bundleURL: URL,
        mainExecutableRelativePath: String
    ) throws -> Data {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: bundleURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw LCSelfSignerError.signingFailed("Unable to enumerate bundle '\(bundleURL.lastPathComponent)'.")
        }

        var entries: [(relPath: String, url: URL, isSymlink: Bool)] = []
        while let url = enumerator.nextObject() as? URL {
            guard let rel = relativePath(of: url, inside: bundleURL) else { continue }
            if rel == "_CodeSignature" || rel.hasPrefix("_CodeSignature/") {
                enumerator.skipDescendants()
                continue
            }
            if rel == mainExecutableRelativePath { continue }

            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true {
                entries.append((rel, url, true))
            } else if vals?.isRegularFile == true {
                entries.append((rel, url, false))
            }
        }

        entries.sort { $0.relPath < $1.relPath }

        var files: [String: Any] = [:]
        var files2: [String: Any] = [:]

        for entry in entries {
            let fileName = entry.url.lastPathComponent
            let omitBoth = (fileName == ".DS_Store") || entry.relPath.hasSuffix(".lproj/locversion.plist")
            let omitV2 = (entry.relPath == "Info.plist") || (entry.relPath == "PkgInfo")

            if entry.isSymlink {
                if !omitBoth && !omitV2,
                   let destination = try? fm.destinationOfSymbolicLink(atPath: entry.url.path) {
                    files2[entry.relPath] = ["symlink": destination]
                }
                continue
            }

            if omitBoth { continue }

            let (sha1, sha256) = try hashFileSHA1AndSHA256(at: entry.url)
            files[entry.relPath] = sha1
            if !omitV2 {
                files2[entry.relPath] = ["hash2": sha256]
            }
        }

        let rules: [String: Any] = [
            "^.*": true,
            "^.*\\.lproj/": ["optional": true, "weight": 1000.0] as [String: Any],
            "^.*\\.lproj/locversion.plist$": ["omit": true, "weight": 1100.0] as [String: Any],
            "^Base\\.lproj/": ["weight": 1010.0] as [String: Any],
            "^version.plist$": true
        ]

        let rules2: [String: Any] = [
            ".*\\.dSYM($|/)": ["weight": 11.0] as [String: Any],
            "^(.*/)?\\.DS_Store$": ["omit": true, "weight": 2000.0] as [String: Any],
            "^.*": true,
            "^.*\\.lproj/": ["optional": true, "weight": 1000.0] as [String: Any],
            "^.*\\.lproj/locversion.plist$": ["omit": true, "weight": 1100.0] as [String: Any],
            "^Base\\.lproj/": ["weight": 1010.0] as [String: Any],
            "^Info\\.plist$": ["omit": true, "weight": 20.0] as [String: Any],
            "^PkgInfo$": ["omit": true, "weight": 20.0] as [String: Any],
            "^embedded\\.provisionprofile$": ["weight": 20.0] as [String: Any],
            "^version\\.plist$": ["weight": 20.0] as [String: Any]
        ]

        let plist: [String: Any] = [
            "files": files,
            "files2": files2,
            "rules": rules,
            "rules2": rules2
        ]

        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    private static func hashFileSHA1AndSHA256(at url: URL) throws -> (sha1: Data, sha256: Data) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var sha1 = Insecure.SHA1()
        var sha256 = SHA256()

        while true {
            let chunk: Data = try autoreleasepool {
                try handle.read(upToCount: 1 << 20) ?? Data()
            }
            if chunk.isEmpty { break }
            sha1.update(data: chunk)
            sha256.update(data: chunk)
        }

        return (Data(sha1.finalize()), Data(sha256.finalize()))
    }
}

// MARK: - Signing Identity (PKCS#12 + WWDR G3)

private struct SigningIdentity {
    let leafCertDER: Data
    let issuerDER: Data
    let serialDER: Data
    let commonName: String
    let teamID: String
    let privateKey: SecKey
    let rsaBlockSize: Int

    static func load(p12Data: Data, password: String, teamID: String) throws -> SigningIdentity {
        let identity: SecIdentity
        do {
            identity = try LiveContainerSwiftUI.PKCS12Parser.identity(with: p12Data, password: password)
        } catch {
            if !password.isEmpty,
               let fallback = try? LiveContainerSwiftUI.PKCS12Parser.identity(with: p12Data, password: "") {
                identity = fallback
            } else {
                throw LCSelfSignerError.signingFailed("Could not parse PKCS#12 signing identity: \(error.localizedDescription)")
            }
        }

        var certRef: SecCertificate?
        let certStatus = SecIdentityCopyCertificate(identity, &certRef)
        guard certStatus == errSecSuccess, let cert = certRef else {
            throw LCSelfSignerError.signingFailed("Could not extract certificate from signing identity (OSStatus \(certStatus)).")
        }

        var keyRef: SecKey?
        let keyStatus = SecIdentityCopyPrivateKey(identity, &keyRef)
        guard keyStatus == errSecSuccess, let privateKey = keyRef else {
            throw LCSelfSignerError.signingFailed("Could not extract private key from signing identity (OSStatus \(keyStatus)).")
        }

        let leafDER = SecCertificateCopyData(cert) as Data
        let parsed = try DERCodec.parseCertificateInfo(leafDER)
        let commonName = parsed.commonName
            ?? (SecCertificateCopySubjectSummary(cert) as String?)
            ?? "Apple Development"

        let blockSize = SecKeyGetBlockSize(privateKey)
        guard blockSize > 0 else {
            throw LCSelfSignerError.signingFailed("Signing private key reported invalid block size.")
        }

        return SigningIdentity(
            leafCertDER: leafDER,
            issuerDER: parsed.issuerRaw,
            serialDER: parsed.serialRaw,
            commonName: commonName,
            teamID: teamID,
            privateKey: privateKey,
            rsaBlockSize: blockSize
        )
    }

    func rsaSignSHA256(_ message: Data) throws -> Data {
        var cfError: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(
            privateKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            message as CFData,
            &cfError
        ) as Data? else {
            let reason = cfError.map { ($0.takeRetainedValue() as Error).localizedDescription }
                ?? "Unknown Security framework error"
            throw LCSelfSignerError.signingFailed("RSA SHA-256 signature failed: \(reason)")
        }
        return sig
    }

    /// Apple Worldwide Developer Relations Certification Authority G3 (DER, 1109 bytes).
    static let appleWWDRG3DER = Data([
        0x30, 0x82, 0x04, 0x51, 0x30, 0x82, 0x03, 0x39, 0xa0, 0x03, 0x02, 0x01,
        0x02, 0x02, 0x10, 0x7c, 0xaf, 0x69, 0x0a, 0x25, 0xb7, 0x39, 0xfe, 0x7b,
        0x9b, 0x44, 0x7a, 0xc1, 0x78, 0xc5, 0xee, 0x30, 0x0d, 0x06, 0x09, 0x2a,
        0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b, 0x05, 0x00, 0x30, 0x62,
        0x31, 0x0b, 0x30, 0x09, 0x06, 0x03, 0x55, 0x04, 0x06, 0x13, 0x02, 0x55,
        0x53, 0x31, 0x13, 0x30, 0x11, 0x06, 0x03, 0x55, 0x04, 0x0a, 0x13, 0x0a,
        0x41, 0x70, 0x70, 0x6c, 0x65, 0x20, 0x49, 0x6e, 0x63, 0x2e, 0x31, 0x26,
        0x30, 0x24, 0x06, 0x03, 0x55, 0x04, 0x0b, 0x13, 0x1d, 0x41, 0x70, 0x70,
        0x6c, 0x65, 0x20, 0x43, 0x65, 0x72, 0x74, 0x69, 0x66, 0x69, 0x63, 0x61,
        0x74, 0x69, 0x6f, 0x6e, 0x20, 0x41, 0x75, 0x74, 0x68, 0x6f, 0x72, 0x69,
        0x74, 0x79, 0x31, 0x16, 0x30, 0x14, 0x06, 0x03, 0x55, 0x04, 0x03, 0x13,
        0x0d, 0x41, 0x70, 0x70, 0x6c, 0x65, 0x20, 0x52, 0x6f, 0x6f, 0x74, 0x20,
        0x43, 0x41, 0x30, 0x1e, 0x17, 0x0d, 0x32, 0x30, 0x30, 0x32, 0x31, 0x39,
        0x31, 0x38, 0x31, 0x33, 0x34, 0x37, 0x5a, 0x17, 0x0d, 0x33, 0x30, 0x30,
        0x32, 0x32, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x5a, 0x30, 0x75,
        0x31, 0x44, 0x30, 0x42, 0x06, 0x03, 0x55, 0x04, 0x03, 0x0c, 0x3b, 0x41,
        0x70, 0x70, 0x6c, 0x65, 0x20, 0x57, 0x6f, 0x72, 0x6c, 0x64, 0x77, 0x69,
        0x64, 0x65, 0x20, 0x44, 0x65, 0x76, 0x65, 0x6c, 0x6f, 0x70, 0x65, 0x72,
        0x20, 0x52, 0x65, 0x6c, 0x61, 0x74, 0x69, 0x6f, 0x6e, 0x73, 0x20, 0x43,
        0x65, 0x72, 0x74, 0x69, 0x66, 0x69, 0x63, 0x61, 0x74, 0x69, 0x6f, 0x6e,
        0x20, 0x41, 0x75, 0x74, 0x68, 0x6f, 0x72, 0x69, 0x74, 0x79, 0x31, 0x0b,
        0x30, 0x09, 0x06, 0x03, 0x55, 0x04, 0x0b, 0x0c, 0x02, 0x47, 0x33, 0x31,
        0x13, 0x30, 0x11, 0x06, 0x03, 0x55, 0x04, 0x0a, 0x0c, 0x0a, 0x41, 0x70,
        0x70, 0x6c, 0x65, 0x20, 0x49, 0x6e, 0x63, 0x2e, 0x31, 0x0b, 0x30, 0x09,
        0x06, 0x03, 0x55, 0x04, 0x06, 0x13, 0x02, 0x55, 0x53, 0x30, 0x82, 0x01,
        0x22, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01,
        0x01, 0x01, 0x05, 0x00, 0x03, 0x82, 0x01, 0x0f, 0x00, 0x30, 0x82, 0x01,
        0x0a, 0x02, 0x82, 0x01, 0x01, 0x00, 0xd8, 0xf5, 0x89, 0xfc, 0xa8, 0x59,
        0x0b, 0x87, 0xc7, 0x4c, 0x91, 0x2e, 0x2d, 0x56, 0x90, 0xd3, 0x78, 0x1d,
        0xa4, 0x30, 0xe9, 0xa5, 0x48, 0xef, 0x0b, 0x43, 0xbf, 0x2d, 0x84, 0xfb,
        0x24, 0x5d, 0x45, 0x1b, 0xe5, 0xeb, 0x59, 0x36, 0x12, 0x5c, 0x54, 0x64,
        0x9e, 0x6c, 0x62, 0x2d, 0xb4, 0xc6, 0x97, 0xca, 0xcc, 0x3c, 0xf6, 0xd6,
        0x06, 0x91, 0xfc, 0xe5, 0x02, 0xa6, 0x1c, 0x6a, 0xb4, 0x79, 0xd5, 0x67,
        0xcb, 0xac, 0xe9, 0x3f, 0x07, 0x11, 0xe1, 0x84, 0xbc, 0x47, 0x1d, 0x66,
        0x8e, 0x39, 0xa2, 0xe8, 0xb4, 0x49, 0xed, 0x3a, 0xd2, 0xe1, 0x10, 0x60,
        0x7a, 0x8e, 0x93, 0x8c, 0xca, 0xc0, 0xda, 0x0c, 0xc0, 0x83, 0xd0, 0xe3,
        0xf9, 0x91, 0xd6, 0xa7, 0x8c, 0xc8, 0xc1, 0x73, 0xe2, 0xae, 0x46, 0xd1,
        0x62, 0x9d, 0x92, 0xa8, 0x90, 0x60, 0x37, 0x7d, 0x68, 0x96, 0xcd, 0x8d,
        0xe0, 0xfc, 0x9b, 0xfa, 0x78, 0xbb, 0xe3, 0x7b, 0xaf, 0x2d, 0x17, 0xdd,
        0x5b, 0xfe, 0x80, 0x59, 0x23, 0x75, 0x17, 0xb8, 0x12, 0xc1, 0xed, 0x1b,
        0xe5, 0x34, 0xce, 0xfe, 0x22, 0xb5, 0x9e, 0x49, 0xb0, 0xe5, 0x55, 0xbf,
        0x8f, 0x84, 0xa2, 0x3c, 0xa8, 0xba, 0xc5, 0x86, 0x95, 0x16, 0xe4, 0x00,
        0xc9, 0x9f, 0x03, 0xd0, 0xcc, 0xb3, 0x3a, 0x16, 0x7b, 0xd6, 0x05, 0x5c,
        0x9d, 0xeb, 0x47, 0xae, 0x0d, 0xb5, 0x2d, 0x8c, 0x0e, 0x69, 0x4d, 0x40,
        0xd0, 0x4b, 0x4c, 0x3b, 0x04, 0x9e, 0x8d, 0x21, 0xb1, 0xac, 0x2e, 0x43,
        0x54, 0x30, 0xce, 0xc1, 0x8a, 0x86, 0x94, 0x98, 0x4b, 0xdf, 0x6a, 0x0d,
        0x3f, 0xfe, 0xfb, 0x1c, 0xae, 0x97, 0x17, 0xc2, 0x78, 0x0a, 0x30, 0xe0,
        0x5f, 0x1f, 0x54, 0x3b, 0x49, 0xb7, 0x25, 0x00, 0x1a, 0x37, 0x82, 0xd2,
        0x56, 0x97, 0xa5, 0x52, 0x49, 0x7c, 0x60, 0x38, 0x9b, 0xef, 0x02, 0x03,
        0x01, 0x00, 0x01, 0xa3, 0x81, 0xef, 0x30, 0x81, 0xec, 0x30, 0x12, 0x06,
        0x03, 0x55, 0x1d, 0x13, 0x01, 0x01, 0xff, 0x04, 0x08, 0x30, 0x06, 0x01,
        0x01, 0xff, 0x02, 0x01, 0x00, 0x30, 0x1f, 0x06, 0x03, 0x55, 0x1d, 0x23,
        0x04, 0x18, 0x30, 0x16, 0x80, 0x14, 0x2b, 0xd0, 0x69, 0x47, 0x94, 0x76,
        0x09, 0xfe, 0xf4, 0x6b, 0x8d, 0x2e, 0x40, 0xa6, 0xf7, 0x47, 0x4d, 0x7f,
        0x08, 0x5e, 0x30, 0x44, 0x06, 0x08, 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07,
        0x01, 0x01, 0x04, 0x38, 0x30, 0x36, 0x30, 0x34, 0x06, 0x08, 0x2b, 0x06,
        0x01, 0x05, 0x05, 0x07, 0x30, 0x01, 0x86, 0x28, 0x68, 0x74, 0x74, 0x70,
        0x3a, 0x2f, 0x2f, 0x6f, 0x63, 0x73, 0x70, 0x2e, 0x61, 0x70, 0x70, 0x6c,
        0x65, 0x2e, 0x63, 0x6f, 0x6d, 0x2f, 0x6f, 0x63, 0x73, 0x70, 0x30, 0x33,
        0x2d, 0x61, 0x70, 0x70, 0x6c, 0x65, 0x72, 0x6f, 0x6f, 0x74, 0x63, 0x61,
        0x30, 0x2e, 0x06, 0x03, 0x55, 0x1d, 0x1f, 0x04, 0x27, 0x30, 0x25, 0x30,
        0x23, 0xa0, 0x21, 0xa0, 0x1f, 0x86, 0x1d, 0x68, 0x74, 0x74, 0x70, 0x3a,
        0x2f, 0x2f, 0x63, 0x72, 0x6c, 0x2e, 0x61, 0x70, 0x70, 0x6c, 0x65, 0x2e,
        0x63, 0x6f, 0x6d, 0x2f, 0x72, 0x6f, 0x6f, 0x74, 0x2e, 0x63, 0x72, 0x6c,
        0x30, 0x1d, 0x06, 0x03, 0x55, 0x1d, 0x0e, 0x04, 0x16, 0x04, 0x14, 0x09,
        0xfe, 0xc0, 0x15, 0x90, 0xf9, 0xaf, 0x64, 0x0a, 0x92, 0x12, 0xb9, 0x26,
        0x28, 0x63, 0x0c, 0x97, 0xec, 0xa7, 0xb2, 0x30, 0x0e, 0x06, 0x03, 0x55,
        0x1d, 0x0f, 0x01, 0x01, 0xff, 0x04, 0x04, 0x03, 0x02, 0x01, 0x06, 0x30,
        0x10, 0x06, 0x0a, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x63, 0x64, 0x06, 0x02,
        0x01, 0x04, 0x02, 0x05, 0x00, 0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48,
        0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b, 0x05, 0x00, 0x03, 0x82, 0x01, 0x01,
        0x00, 0xad, 0x65, 0x13, 0xe8, 0xf6, 0xe0, 0x81, 0x77, 0x44, 0x02, 0x47,
        0x42, 0xbe, 0x5f, 0xa5, 0x39, 0x20, 0xea, 0x62, 0xa9, 0xfd, 0xc5, 0x90,
        0xc9, 0x73, 0x13, 0xd5, 0x9e, 0x9b, 0xd0, 0xaa, 0x0f, 0x8d, 0x8d, 0xcb,
        0xed, 0x01, 0xcf, 0x6c, 0x28, 0x40, 0x5b, 0xc7, 0x55, 0x24, 0x41, 0xf8,
        0xfc, 0xcf, 0xc1, 0xb5, 0x23, 0xe9, 0xdc, 0xec, 0xf1, 0x6f, 0xca, 0x80,
        0x1d, 0x77, 0xc2, 0xc4, 0x61, 0x49, 0x25, 0x67, 0xaf, 0x0f, 0xca, 0x39,
        0x25, 0xad, 0xd3, 0xe3, 0x7a, 0xcc, 0x33, 0x28, 0x0d, 0x0e, 0x2e, 0xa1,
        0x57, 0x40, 0x73, 0xfa, 0xe6, 0x5c, 0xae, 0x06, 0x51, 0x29, 0xed, 0xe3,
        0x85, 0x0c, 0x4f, 0x61, 0xdc, 0x32, 0x16, 0x8b, 0x77, 0xd0, 0x44, 0xca,
        0x5d, 0x72, 0x03, 0x31, 0x46, 0x9c, 0xae, 0x9b, 0x40, 0x1a, 0xfa, 0xf4,
        0xe0, 0xd3, 0x3e, 0xfa, 0x2f, 0x8c, 0x66, 0x9f, 0x97, 0xc4, 0x54, 0x59,
        0xef, 0xd2, 0x48, 0xf4, 0x07, 0x99, 0x49, 0x60, 0x59, 0x19, 0xc7, 0xdd,
        0x94, 0xd1, 0xc0, 0xc1, 0x6c, 0x7f, 0x78, 0x21, 0xef, 0x0c, 0xeb, 0x3b,
        0x6c, 0x99, 0x82, 0x4b, 0x52, 0x60, 0x38, 0xb5, 0x39, 0x82, 0x6d, 0xec,
        0x52, 0x31, 0x53, 0xbe, 0x0f, 0x91, 0x4c, 0x49, 0x49, 0x74, 0x8f, 0xa6,
        0x51, 0xcb, 0x84, 0x47, 0x4e, 0x1d, 0x75, 0x27, 0x6e, 0xbd, 0xf9, 0xd2,
        0x5c, 0xf3, 0x7f, 0xc2, 0x6c, 0x0b, 0x09, 0x36, 0xe2, 0x64, 0xe4, 0xc2,
        0x37, 0x03, 0x14, 0x19, 0xd5, 0xea, 0x6a, 0x94, 0xaa, 0xa9, 0xdb, 0xfe,
        0xf6, 0x9a, 0x08, 0x67, 0x8b, 0xef, 0x2b, 0xb8, 0xaa, 0x17, 0x49, 0x83,
        0xaf, 0xcf, 0xcb, 0xbc, 0xe9, 0xcf, 0xea, 0x95, 0x71, 0xb0, 0xb4, 0x45,
        0xa2, 0xcc, 0xe5, 0x87, 0xaa, 0x0a, 0xc3, 0x41, 0x3a, 0x79, 0x5c, 0xda,
        0x50, 0x34, 0x9d, 0x95, 0x3b
    ])
}

// MARK: - Mach-O Native Code Signer

private struct MachOSignTarget {
    let identifier: String
    let entitlements: [String: Any]?
    let infoPlistData: Data?
    let codeResourcesData: Data?
}

private enum MachOSigner {
    private static let pageShift: UInt8 = 14
    private static let pageSize: Int = 1 << 14

    private static let mhMagic64: UInt32 = 0xFEEDFACF
    private static let fatMagicBig: UInt32 = 0xCAFEBABE
    private static let fatMagic64Big: UInt32 = 0xCAFEBABF
    private static let cpuTypeARM64: UInt32 = 0x0100000C
    private static let cpuTypeAppleGPU: UInt32 = 0x01000013
    private static let mhExecute: UInt32 = 0x2

    private static let lcSegment64: UInt32 = 0x19
    private static let lcUUID: UInt32 = 0x1B
    private static let lcCodeSignature: UInt32 = 0x1D

    private static let csMagicRequirement: UInt32 = 0xFADE0C00
    private static let csMagicRequirements: UInt32 = 0xFADE0C01
    private static let csMagicCodeDirectory: UInt32 = 0xFADE0C02
    private static let csMagicEmbeddedSignature: UInt32 = 0xFADE0CC0
    private static let csMagicEntitlements: UInt32 = 0xFADE7171
    private static let csMagicDEREntitlements: UInt32 = 0xFADE7172
    private static let csMagicBlobWrapper: UInt32 = 0xFADE0B01

    private static let slotCodeDirectory: UInt32 = 0
    private static let slotInfo: UInt32 = 1
    private static let slotRequirements: UInt32 = 2
    private static let slotResources: UInt32 = 3
    private static let slotEntitlements: UInt32 = 5
    private static let slotDEREntitlements: UInt32 = 7
    private static let slotSignature: UInt32 = 0x10000

    private static let csExecSegMainBinary: UInt64 = 0x1
    private static let csExecSegAllowUnsigned: UInt64 = 0x10
    private static let csExecSegCanLoadCDHash: UInt64 = 0x100
    private static let csExecSegCanExecCDHash: UInt64 = 0x200

    static func isSignableMachOFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 32), header.count >= 8 else { return false }

        let beMagic = readUInt32BE(header, at: 0)
        if beMagic == fatMagicBig {
            // Distinguish Universal Mach-O binaries from Java .class files (bytecode version >= 45).
            let nfatArch = readUInt32BE(header, at: 4)
            return nfatArch >= 1 && nfatArch <= 32
        }

        guard header.count >= 32 else { return false }
        let leMagic = readUInt32LE(header, at: 0)
        if leMagic == mhMagic64 {
            let cpuType = readUInt32LE(header, at: 4)
            if cpuType == cpuTypeAppleGPU { return false }
            return cpuType == cpuTypeARM64
        }
        return false
    }

    static func machOUUID(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let slice = locateARM64Slice(in: handle),
              let headerData = try? readHeaderAndCommands(from: handle, sliceOffset: slice.offset, sliceSize: slice.size),
              let parsed = try? parseThinMachOHeader(headerData, sliceSize: slice.size) else {
            return nil
        }
        return parsed.uuid
    }

    static func extractXMLEntitlements(at url: URL) -> Data? {
        guard let superBlob = readCodeSignatureSuperBlob(at: url) else {
            return nil
        }
        return extractSubBlob(from: superBlob, slotType: slotEntitlements, expectedMagic: csMagicEntitlements)
    }

    static func extractCMSSignature(at url: URL) -> Data? {
        guard let superBlob = readCodeSignatureSuperBlob(at: url) else {
            return nil
        }
        guard let cms = extractSubBlob(from: superBlob, slotType: slotSignature, expectedMagic: csMagicBlobWrapper),
              !cms.isEmpty else {
            return nil
        }
        return cms
    }

    static func signMachO(at url: URL, target: MachOSignTarget, identity: SigningIdentity) throws {
        let fm = FileManager.default
        let sourceHandle = try FileHandle(forReadingFrom: url)
        var sourceClosed = false
        defer {
            if !sourceClosed {
                try? sourceHandle.close()
            }
        }

        let fileSize = try sourceHandle.seekToEnd()
        guard fileSize >= 8 else {
            throw LCSelfSignerError.signingFailed("Mach-O binary '\(target.identifier)' is empty or truncated.")
        }

        let leading = try readExact(from: sourceHandle, at: 0, count: 8)
        let beMagic = readUInt32BE(leading, at: 0)
        if beMagic == fatMagic64Big {
            throw LCSelfSignerError.signingFailed("64-bit FAT Mach-O binaries are not supported.")
        }

        let parentDir = url.deletingLastPathComponent()
        let tempOutputURL = parentDir.appendingPathComponent(".lc-sign-\(UUID().uuidString).tmp")
        var tempCleanupURLs: [URL] = [tempOutputURL]
        defer {
            for tempURL in tempCleanupURLs {
                if fm.fileExists(atPath: tempURL.path) {
                    try? fm.removeItem(at: tempURL)
                }
            }
        }

        if beMagic == fatMagicBig {
            let nfat = Int(readUInt32BE(leading, at: 4))
            let fatHeaderSize = 8 + nfat * 20
            guard nfat >= 1, nfat <= 32, UInt64(fatHeaderSize) <= fileSize else {
                throw LCSelfSignerError.signingFailed("Invalid FAT Mach-O header in '\(target.identifier)'.")
            }

            let fatHeaderData = try readExact(from: sourceHandle, at: 0, count: fatHeaderSize)

            struct FatSlicePlan {
                let cpuType: UInt32
                let cpuSubtype: UInt32
                let align: UInt32
                let sourceOffset: UInt64
                let signedSliceURL: URL?
                let outputSize: UInt64
            }

            var plans: [FatSlicePlan] = []
            plans.reserveCapacity(nfat)

            for i in 0..<nfat {
                let base = 8 + i * 20
                let cpuType = readUInt32BE(fatHeaderData, at: base)
                let cpuSub = readUInt32BE(fatHeaderData, at: base + 4)
                let offset = UInt64(readUInt32BE(fatHeaderData, at: base + 8))
                let size = UInt64(readUInt32BE(fatHeaderData, at: base + 12))
                let align = max(readUInt32BE(fatHeaderData, at: base + 16), 4)
                guard offset + size <= fileSize else {
                    throw LCSelfSignerError.signingFailed("FAT slice out of bounds in '\(target.identifier)'.")
                }

                if cpuType == cpuTypeARM64 {
                    let tempSliceURL = parentDir.appendingPathComponent(".lc-slice-\(UUID().uuidString)-\(i).tmp")
                    tempCleanupURLs.append(tempSliceURL)
                    let signedSize = try signThinARM64Slice(
                        sourceHandle: sourceHandle,
                        sliceOffset: offset,
                        sliceSize: size,
                        destinationURL: tempSliceURL,
                        target: target,
                        identity: identity
                    )
                    plans.append(
                        FatSlicePlan(
                            cpuType: cpuType,
                            cpuSubtype: cpuSub,
                            align: align,
                            sourceOffset: offset,
                            signedSliceURL: tempSliceURL,
                            outputSize: signedSize
                        )
                    )
                } else {
                    plans.append(
                        FatSlicePlan(
                            cpuType: cpuType,
                            cpuSubtype: cpuSub,
                            align: align,
                            sourceOffset: offset,
                            signedSliceURL: nil,
                            outputSize: size
                        )
                    )
                }
            }

            var cursor = UInt64(fatHeaderSize)
            var outOffsets: [UInt64] = []
            outOffsets.reserveCapacity(plans.count)
            for plan in plans {
                let boundary = UInt64(1) << UInt64(min(plan.align, 16))
                cursor = (cursor + boundary - 1) & ~(boundary - 1)
                guard cursor <= UInt64(UInt32.max), plan.outputSize <= UInt64(UInt32.max) else {
                    throw LCSelfSignerError.signingFailed("FAT binary '\(target.identifier)' exceeds 4 GiB limit.")
                }
                outOffsets.append(cursor)
                cursor += plan.outputSize
            }

            guard fm.createFile(atPath: tempOutputURL.path, contents: nil) else {
                throw LCSelfSignerError.signingFailed("Could not create temporary file while signing '\(target.identifier)'.")
            }
            let outHandle = try FileHandle(forWritingTo: tempOutputURL)
            defer { try? outHandle.close() }

            var outFatHeader = Data(capacity: fatHeaderSize)
            appendUInt32BE(&outFatHeader, fatMagicBig)
            appendUInt32BE(&outFatHeader, UInt32(plans.count))
            for (plan, off) in zip(plans, outOffsets) {
                appendUInt32BE(&outFatHeader, plan.cpuType)
                appendUInt32BE(&outFatHeader, plan.cpuSubtype)
                appendUInt32BE(&outFatHeader, UInt32(off))
                appendUInt32BE(&outFatHeader, UInt32(plan.outputSize))
                appendUInt32BE(&outFatHeader, plan.align)
            }
            try outHandle.write(contentsOf: outFatHeader)

            var writtenCursor = UInt64(outFatHeader.count)
            for (plan, off) in zip(plans, outOffsets) {
                if off > writtenCursor {
                    try writeZeroPadding(to: outHandle, count: Int(off - writtenCursor))
                    writtenCursor = off
                }
                if let signedURL = plan.signedSliceURL {
                    let sliceHandle = try FileHandle(forReadingFrom: signedURL)
                    defer { try? sliceHandle.close() }
                    try copyRange(from: sliceHandle, offset: 0, length: plan.outputSize, to: outHandle)
                } else {
                    try copyRange(from: sourceHandle, offset: plan.sourceOffset, length: plan.outputSize, to: outHandle)
                }
                writtenCursor += plan.outputSize
            }
            try outHandle.close()
        } else {
            _ = try signThinARM64Slice(
                sourceHandle: sourceHandle,
                sliceOffset: 0,
                sliceSize: fileSize,
                destinationURL: tempOutputURL,
                target: target,
                identity: identity
            )
        }

        try sourceHandle.close()
        sourceClosed = true
        try replaceSignedBinaryAtomically(tempURL: tempOutputURL, targetURL: url)
    }

    static func verifySealedSlots(
        at executableURL: URL,
        expectedInfoPlist: Data,
        expectedCodeResources: Data,
        bundleLabel: String
    ) throws {
        guard let sb = readCodeSignatureSuperBlob(at: executableURL) else {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': missing LC_CODE_SIGNATURE.")
        }

        guard sb.count >= 12, readUInt32BE(sb, at: 0) == csMagicEmbeddedSignature else {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': bad SuperBlob magic.")
        }
        let count = Int(readUInt32BE(sb, at: 8))
        guard 12 + count * 8 <= sb.count else {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': truncated SuperBlob index.")
        }

        var cdData: Data?
        for i in 0..<count {
            let slotType = readUInt32BE(sb, at: 12 + i * 8)
            let offset = Int(readUInt32BE(sb, at: 16 + i * 8))
            if slotType == slotCodeDirectory, offset + 8 <= sb.count {
                let len = Int(readUInt32BE(sb, at: offset + 4))
                if len >= 8, offset + len <= sb.count {
                    cdData = sb.subdata(in: offset..<(offset + len))
                }
                break
            }
        }

        guard let cd = cdData, cd.count >= 0x58 else {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': missing CodeDirectory.")
        }

        let hashOffset = Int(readUInt32BE(cd, at: 16))
        let nSpecial = Int(readUInt32BE(cd, at: 24))

        func slotHash(_ slot: Int) -> Data? {
            guard slot >= 1, slot <= nSpecial else { return nil }
            let pos = hashOffset - slot * 32
            guard pos >= 0, pos + 32 <= cd.count else { return nil }
            return cd.subdata(in: pos..<(pos + 32))
        }

        if let infoHash = slotHash(Int(slotInfo)), infoHash != sha256(expectedInfoPlist) {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': Info.plist hash mismatch.")
        }
        if let resHash = slotHash(Int(slotResources)), resHash != sha256(expectedCodeResources) {
            throw LCSelfSignerError.signingFailed("Verification failed for '\(bundleLabel)': CodeResources hash mismatch.")
        }
    }

    // MARK: - Thin ARM64 Mach-O Implementation (Streaming / Low-RAM)

    private static let streamChunkSize = 1 << 20 // 1 MiB
    private static let maxSuperBlobReadBytes = 16 * 1024 * 1024

    private struct Segment64 {
        let vmsize: UInt64
        let fileoff: UInt64
        let filesize: UInt64
        let cmdOffset: Int
    }

    private struct SignatureCommand {
        let cmdOffset: Int
        let dataoff: UInt32
        let datasize: UInt32
    }

    private struct ParsedThinMachO {
        let filetype: UInt32
        let ncmds: UInt32
        let sizeofcmds: UInt32
        let text: Segment64
        let linkedit: Segment64
        let lastFileOff: UInt64
        let firstSectionOffset: UInt32?
        let signature: SignatureCommand?
        let uuid: String?
    }

    private static func locateARM64Slice(in handle: FileHandle) -> (offset: UInt64, size: UInt64)? {
        guard let fileSize = try? handle.seekToEnd(), fileSize >= 8,
              let head = try? readExact(from: handle, at: 0, count: 8) else {
            return nil
        }

        if readUInt32LE(head, at: 0) == mhMagic64 {
            guard fileSize >= 32, readUInt32LE(head, at: 4) == cpuTypeARM64 else { return nil }
            return (0, fileSize)
        }

        if readUInt32BE(head, at: 0) == fatMagicBig {
            let nfat = Int(readUInt32BE(head, at: 4))
            let fatHeaderSize = 8 + nfat * 20
            guard nfat >= 1, nfat <= 32, UInt64(fatHeaderSize) <= fileSize,
                  let fatHeader = try? readExact(from: handle, at: 0, count: fatHeaderSize) else {
                return nil
            }
            for i in 0..<nfat {
                let base = 8 + i * 20
                let cpu = readUInt32BE(fatHeader, at: base)
                let off = UInt64(readUInt32BE(fatHeader, at: base + 8))
                let size = UInt64(readUInt32BE(fatHeader, at: base + 12))
                if cpu == cpuTypeARM64, size >= 32, off + size <= fileSize {
                    return (off, size)
                }
            }
        }
        return nil
    }

    private static func readHeaderAndCommands(
        from handle: FileHandle,
        sliceOffset: UInt64,
        sliceSize: UInt64
    ) throws -> Data {
        guard sliceSize >= 32 else {
            throw LCSelfSignerError.signingFailed("Truncated Mach-O header.")
        }
        let header = try readExact(from: handle, at: sliceOffset, count: 32)
        let magic = readUInt32LE(header, at: 0)
        guard magic == mhMagic64 else {
            throw LCSelfSignerError.signingFailed("Unsupported Mach-O format (only 64-bit ARM64 binaries are supported).")
        }
        let cpuType = readUInt32LE(header, at: 4)
        guard cpuType == cpuTypeARM64 else {
            throw LCSelfSignerError.signingFailed("Unsupported Mach-O CPU architecture (\(String(format: "0x%x", cpuType))).")
        }
        let sizeofcmds = readUInt32LE(header, at: 20)
        let commandsEnd = 32 + UInt64(sizeofcmds)
        guard commandsEnd <= sliceSize, commandsEnd <= 32 * 1024 * 1024 else {
            throw LCSelfSignerError.signingFailed("Mach-O load commands extend past end of file.")
        }
        return try readExact(from: handle, at: sliceOffset, count: Int(commandsEnd))
    }

    private static func readCodeSignatureSuperBlob(at url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let slice = locateARM64Slice(in: handle),
              let headerData = try? readHeaderAndCommands(from: handle, sliceOffset: slice.offset, sliceSize: slice.size),
              let parsed = try? parseThinMachOHeader(headerData, sliceSize: slice.size),
              let sig = parsed.signature else {
            return nil
        }
        let sigOffset = UInt64(sig.dataoff)
        let sigSize = UInt64(sig.datasize)
        guard sigSize >= 12,
              sigSize <= UInt64(maxSuperBlobReadBytes),
              sigOffset + sigSize <= slice.size else {
            return nil
        }
        return try? readExact(from: handle, at: slice.offset + sigOffset, count: Int(sigSize))
    }

    private static func extractSubBlob(
        from superBlob: Data,
        slotType targetSlot: UInt32,
        expectedMagic: UInt32
    ) -> Data? {
        guard superBlob.count >= 12,
              readUInt32BE(superBlob, at: 0) == csMagicEmbeddedSignature else {
            return nil
        }
        let count = Int(readUInt32BE(superBlob, at: 8))
        guard 12 + count * 8 <= superBlob.count else { return nil }

        for i in 0..<count {
            let slotType = readUInt32BE(superBlob, at: 12 + i * 8)
            let offset = Int(readUInt32BE(superBlob, at: 16 + i * 8))
            if slotType == targetSlot, offset + 8 <= superBlob.count {
                let magic = readUInt32BE(superBlob, at: offset)
                let length = Int(readUInt32BE(superBlob, at: offset + 4))
                if magic == expectedMagic, length >= 8, offset + length <= superBlob.count {
                    return superBlob.subdata(in: (offset + 8)..<(offset + length))
                }
            }
        }
        return nil
    }

    private static func parseThinMachOHeader(_ headerAndCommands: Data, sliceSize: UInt64) throws -> ParsedThinMachO {
        guard headerAndCommands.count >= 32 else {
            throw LCSelfSignerError.signingFailed("Truncated Mach-O header.")
        }
        let magic = readUInt32LE(headerAndCommands, at: 0)
        guard magic == mhMagic64 else {
            throw LCSelfSignerError.signingFailed("Unsupported Mach-O format (only 64-bit ARM64 binaries are supported).")
        }
        let cpuType = readUInt32LE(headerAndCommands, at: 4)
        guard cpuType == cpuTypeARM64 else {
            throw LCSelfSignerError.signingFailed("Unsupported Mach-O CPU architecture (\(String(format: "0x%x", cpuType))).")
        }

        let filetype = readUInt32LE(headerAndCommands, at: 12)
        let ncmds = readUInt32LE(headerAndCommands, at: 16)
        let sizeofcmds = readUInt32LE(headerAndCommands, at: 20)
        let commandsEnd = 32 + Int(sizeofcmds)
        guard commandsEnd <= headerAndCommands.count, UInt64(commandsEnd) <= sliceSize else {
            throw LCSelfSignerError.signingFailed("Mach-O load commands extend past end of file.")
        }

        var textSeg: Segment64?
        var linkeditSeg: Segment64?
        var lastFileOff: UInt64 = 0
        var firstSection: UInt32?
        var signatureCmd: SignatureCommand?
        var uuidString: String?

        var offset = 32
        for _ in 0..<ncmds {
            guard offset + 8 <= commandsEnd else {
                throw LCSelfSignerError.signingFailed("Truncated Mach-O load command.")
            }
            let cmd = readUInt32LE(headerAndCommands, at: offset)
            let cmdsize = Int(readUInt32LE(headerAndCommands, at: offset + 4))
            guard cmdsize >= 8, offset + cmdsize <= commandsEnd else {
                throw LCSelfSignerError.signingFailed("Invalid Mach-O load command size.")
            }

            if cmd == lcSegment64 && cmdsize >= 72 {
                let segNameData = headerAndCommands.subdata(in: (offset + 8)..<(offset + 24))
                let segName = String(decoding: segNameData.prefix { $0 != 0 }, as: UTF8.self)
                let vmsize = readUInt64LE(headerAndCommands, at: offset + 32)
                let fileoff = readUInt64LE(headerAndCommands, at: offset + 40)
                let filesize = readUInt64LE(headerAndCommands, at: offset + 48)
                let nsects = Int(readUInt32LE(headerAndCommands, at: offset + 64))

                let seg = Segment64(vmsize: vmsize, fileoff: fileoff, filesize: filesize, cmdOffset: offset)
                if filesize > 0 {
                    lastFileOff = max(lastFileOff, fileoff)
                }

                for sIdx in 0..<nsects {
                    let sOff = offset + 72 + sIdx * 80
                    if sOff + 80 > offset + cmdsize { break }
                    let sectFileOff = readUInt32LE(headerAndCommands, at: sOff + 48)
                    if sectFileOff > 0 {
                        firstSection = firstSection.map { min($0, sectFileOff) } ?? sectFileOff
                    }
                }

                if segName == "__TEXT" {
                    textSeg = seg
                } else if segName == "__LINKEDIT" {
                    linkeditSeg = seg
                }
            } else if cmd == lcCodeSignature && cmdsize >= 16 {
                let dataoff = readUInt32LE(headerAndCommands, at: offset + 8)
                let datasize = readUInt32LE(headerAndCommands, at: offset + 12)
                signatureCmd = SignatureCommand(cmdOffset: offset, dataoff: dataoff, datasize: datasize)
            } else if cmd == lcUUID && cmdsize >= 24 {
                let rawUUID = headerAndCommands.subdata(in: (offset + 8)..<(offset + 24))
                uuidString = rawUUID.map { String(format: "%02X", $0) }.joined()
            }

            offset += cmdsize
        }

        guard let text = textSeg else {
            throw LCSelfSignerError.signingFailed("Mach-O binary has no __TEXT segment.")
        }
        guard let linkedit = linkeditSeg else {
            throw LCSelfSignerError.signingFailed("Mach-O binary has no __LINKEDIT segment.")
        }

        return ParsedThinMachO(
            filetype: filetype,
            ncmds: ncmds,
            sizeofcmds: sizeofcmds,
            text: text,
            linkedit: linkedit,
            lastFileOff: lastFileOff,
            firstSectionOffset: firstSection,
            signature: signatureCmd,
            uuid: uuidString
        )
    }

    private static func signThinARM64Slice(
        sourceHandle: FileHandle,
        sliceOffset: UInt64,
        sliceSize: UInt64,
        destinationURL: URL,
        target: MachOSignTarget,
        identity: SigningIdentity
    ) throws -> UInt64 {
        var headerAndCommands = try readHeaderAndCommands(
            from: sourceHandle,
            sliceOffset: sliceOffset,
            sliceSize: sliceSize
        )
        let mach = try parseThinMachOHeader(headerAndCommands, sliceSize: sliceSize)

        guard mach.linkedit.fileoff == mach.lastFileOff else {
            throw LCSelfSignerError.signingFailed("__LINKEDIT is not the final segment in '\(target.identifier)'.")
        }

        let linkeditEnd = mach.linkedit.fileoff + mach.linkedit.filesize
        guard linkeditEnd <= sliceSize else {
            throw LCSelfSignerError.signingFailed("__LINKEDIT extends past end of '\(target.identifier)'.")
        }

        let codeEndU64: UInt64
        if let sig = mach.signature {
            if sig.dataoff == 0 && sig.datasize == 0 {
                // Empty LC_CODE_SIGNATURE placeholder: treat as fresh signature at __LINKEDIT end,
                // tolerating harmless trailing zero-padding up to sliceSize.
                if linkeditEnd < sliceSize {
                    guard try isAllZeroRange(in: sourceHandle, start: sliceOffset + linkeditEnd, end: sliceOffset + sliceSize) else {
                        throw LCSelfSignerError.signingFailed("Binary '\(target.identifier)' has trailing data past __LINKEDIT.")
                    }
                }
                codeEndU64 = linkeditEnd
            } else {
                let sigStart = UInt64(sig.dataoff)
                let sigEnd = sigStart + UInt64(sig.datasize)
                if sigEnd == sliceSize && linkeditEnd == sliceSize {
                    codeEndU64 = sigStart
                } else if sigStart >= mach.linkedit.fileoff && sigEnd <= sliceSize {
                    if sigEnd < sliceSize {
                        guard try isAllZeroRange(in: sourceHandle, start: sliceOffset + sigEnd, end: sliceOffset + sliceSize) else {
                            throw LCSelfSignerError.signingFailed("Existing code signature is not at the end of '\(target.identifier)'.")
                        }
                    }
                    codeEndU64 = sigStart
                } else {
                    throw LCSelfSignerError.signingFailed("Invalid existing LC_CODE_SIGNATURE bounds in '\(target.identifier)'.")
                }
            }
        } else {
            if linkeditEnd < sliceSize {
                guard try isAllZeroRange(in: sourceHandle, start: sliceOffset + linkeditEnd, end: sliceOffset + sliceSize) else {
                    throw LCSelfSignerError.signingFailed("Binary '\(target.identifier)' has trailing data past __LINKEDIT.")
                }
            }
            codeEndU64 = linkeditEnd
        }

        guard codeEndU64 >= UInt64(32 + mach.sizeofcmds),
              codeEndU64 >= mach.linkedit.fileoff,
              codeEndU64 <= UInt64(UInt32.max) else {
            throw LCSelfSignerError.signingFailed("Invalid code bounds in '\(target.identifier)'.")
        }

        let codeEnd = Int(codeEndU64)
        let dataoff = (codeEnd + 15) & ~15
        guard dataoff <= Int(UInt32.max) else {
            throw LCSelfSignerError.signingFailed("Binary '\(target.identifier)' exceeds 4 GiB codeLimit.")
        }

        // Build special blobs and special slot hashes.
        let reqBlob = buildRequirementsBlob(identifier: target.identifier, commonName: identity.commonName)
        var specialHashes: [UInt32: Data] = [
            slotRequirements: sha256(reqBlob)
        ]
        var staticBlobs: [(slot: UInt32, payload: Data)] = [
            (slotRequirements, reqBlob)
        ]

        if let infoData = target.infoPlistData {
            specialHashes[slotInfo] = sha256(infoData)
        }
        if let resData = target.codeResourcesData {
            specialHashes[slotResources] = sha256(resData)
        }

        if let entitlements = target.entitlements {
            let xmlPlistData = try PropertyListSerialization.data(
                fromPropertyList: entitlements,
                format: .xml,
                options: 0
            )
            let xmlBlob = wrapBlob(magic: csMagicEntitlements, payload: xmlPlistData)
            let derPayload = try DERCodec.encodeCoreEntitlements(entitlements)
            let derBlob = wrapBlob(magic: csMagicDEREntitlements, payload: derPayload)

            specialHashes[slotEntitlements] = sha256(xmlBlob)
            specialHashes[slotDEREntitlements] = sha256(derBlob)
            staticBlobs.append((slotEntitlements, xmlBlob))
            staticBlobs.append((slotDEREntitlements, derBlob))
        }

        // Exec segment flags: set CS_EXECSEG_ALLOW_UNSIGNED ONLY when get-task-allow == true.
        var execFlags: UInt64 = 0
        if mach.filetype == mhExecute {
            execFlags = csExecSegMainBinary
            if let ents = target.entitlements {
                if isEntitlementTrue(ents["get-task-allow"]) {
                    execFlags |= csExecSegAllowUnsigned
                }
                if isEntitlementTrue(ents["com.apple.private.amfi.can-load-cdhash"]) {
                    execFlags |= csExecSegCanLoadCDHash
                }
                if isEntitlementTrue(ents["com.apple.private.amfi.can-execute-cdhash"]) {
                    execFlags |= csExecSegCanExecCDHash
                }
            }
        }

        let execBase = mach.text.fileoff
        let execLimit = mach.text.fileoff + mach.text.filesize
        let pageCount = (dataoff + pageSize - 1) / pageSize
        let signingDate = Date()

        // Measure exact signature SuperBlob size using a blank CMS structure.
        let blankCD = buildCodeDirectory(
            identifier: target.identifier,
            teamID: identity.teamID,
            codeLimit: UInt32(dataoff),
            specialHashes: specialHashes,
            pageCount: pageCount,
            pageHashesData: Data(repeating: 0, count: pageCount * 32),
            execBase: execBase,
            execLimit: execLimit,
            execFlags: execFlags
        )
        let blankCMS = try buildCMSSignedData(
            codeDirectory: blankCD,
            identity: identity,
            signingDate: signingDate,
            performSign: false
        )
        let wrapperLen = 8 + blankCMS.count
        let totalBlobCount = staticBlobs.count + 2 // + CodeDirectory + Signature wrapper
        let rawSuperBlobLen = 12 + 8 * totalBlobCount + blankCD.count + wrapperLen
            + staticBlobs.reduce(0) { $0 + $1.payload.count }
        let alignedSigSize = (rawSuperBlobLen + 15) & ~15

        // Stream-copy [0..<codeEnd] + alignment padding to destination file in 1 MiB chunks.
        guard FileManager.default.createFile(atPath: destinationURL.path, contents: nil) else {
            throw LCSelfSignerError.signingFailed("Could not create temporary output for '\(target.identifier)'.")
        }
        let destHandle = try FileHandle(forUpdating: destinationURL)
        defer { try? destHandle.close() }

        try copyRange(from: sourceHandle, offset: sliceOffset, length: codeEndU64, to: destHandle)
        if dataoff > codeEnd {
            try writeZeroPadding(to: destHandle, count: dataoff - codeEnd)
        }

        // Patch Mach-O header and __LINKEDIT load commands in-place on the temp file.
        if let sig = mach.signature {
            writeUInt32LE(&headerAndCommands, UInt32(dataoff), at: sig.cmdOffset + 8)
            writeUInt32LE(&headerAndCommands, UInt32(alignedSigSize), at: sig.cmdOffset + 12)
        } else {
            let insertAt = 32 + Int(mach.sizeofcmds)
            guard let firstSec = mach.firstSectionOffset,
                  Int(firstSec) >= insertAt + 16,
                  dataoff >= insertAt + 16 else {
                throw LCSelfSignerError.signingFailed("No header padding space for LC_CODE_SIGNATURE in '\(target.identifier)'.")
            }
            headerAndCommands.append(Data(repeating: 0, count: 16))
            writeUInt32LE(&headerAndCommands, mach.ncmds + 1, at: 16)
            writeUInt32LE(&headerAndCommands, mach.sizeofcmds + 16, at: 20)
            writeUInt32LE(&headerAndCommands, lcCodeSignature, at: insertAt)
            writeUInt32LE(&headerAndCommands, 16, at: insertAt + 4)
            writeUInt32LE(&headerAndCommands, UInt32(dataoff), at: insertAt + 8)
            writeUInt32LE(&headerAndCommands, UInt32(alignedSigSize), at: insertAt + 12)
        }

        let newLinkeditFileSize = UInt64(dataoff) - mach.linkedit.fileoff + UInt64(alignedSigSize)
        let alignedVMSize = (newLinkeditFileSize + 16383) & ~16383
        let newLinkeditVMSize = max(mach.linkedit.vmsize, alignedVMSize)
        writeUInt64LE(&headerAndCommands, newLinkeditVMSize, at: mach.linkedit.cmdOffset + 32)
        writeUInt64LE(&headerAndCommands, newLinkeditFileSize, at: mach.linkedit.cmdOffset + 48)

        try destHandle.seek(toOffset: 0)
        try destHandle.write(contentsOf: headerAndCommands)

        // Stream-hash every 16 KiB page of the patched binary up to dataoff in 1 MiB batches.
        try destHandle.seek(toOffset: 0)
        var pageHashesData = Data()
        pageHashesData.reserveCapacity(pageCount * 32)
        let hashBatchSize = 64 * pageSize // 1 MiB (exact multiple of 16 KiB)
        var remaining = dataoff
        var carry = Data()
        carry.reserveCapacity(pageSize)

        while remaining > 0 {
            try autoreleasepool {
                let toRead = min(hashBatchSize, remaining)
                guard let chunk = try destHandle.read(upToCount: toRead), !chunk.isEmpty else {
                    throw LCSelfSignerError.signingFailed("Unexpected EOF while hashing '\(target.identifier)'.")
                }
                remaining -= chunk.count

                let buffer: Data
                if carry.isEmpty {
                    buffer = chunk
                } else {
                    var combined = Data(capacity: carry.count + chunk.count)
                    combined.append(carry)
                    combined.append(chunk)
                    carry.removeAll(keepingCapacity: true)
                    buffer = combined
                }

                let fullPages = buffer.count / pageSize
                let consumed = fullPages * pageSize
                if fullPages > 0 {
                    buffer.withUnsafeBytes { rawBuf in
                        guard let base = rawBuf.baseAddress else { return }
                        for i in 0..<fullPages {
                            let slice = UnsafeRawBufferPointer(start: base.advanced(by: i * pageSize), count: pageSize)
                            let digest = SHA256.hash(data: slice)
                            digest.withUnsafeBytes { pageHashesData.append(contentsOf: $0) }
                        }
                    }
                }
                if consumed < buffer.count {
                    carry.append(buffer[consumed...])
                }
            }
        }
        if !carry.isEmpty {
            let digest = SHA256.hash(data: carry)
            digest.withUnsafeBytes { pageHashesData.append(contentsOf: $0) }
        }
        guard pageHashesData.count == pageCount * 32 else {
            throw LCSelfSignerError.signingFailed("Page hash count mismatch while signing '\(target.identifier)'.")
        }

        // Build final CodeDirectory, CMS SignedData, and SuperBlob.
        let finalCD = buildCodeDirectory(
            identifier: target.identifier,
            teamID: identity.teamID,
            codeLimit: UInt32(dataoff),
            specialHashes: specialHashes,
            pageCount: pageCount,
            pageHashesData: pageHashesData,
            execBase: execBase,
            execLimit: execLimit,
            execFlags: execFlags
        )
        let finalCMS = try buildCMSSignedData(
            codeDirectory: finalCD,
            identity: identity,
            signingDate: signingDate,
            performSign: true
        )
        let sigWrapperBlob = wrapBlob(magic: csMagicBlobWrapper, payload: finalCMS)

        var finalBlobs = staticBlobs
        finalBlobs.append((slotCodeDirectory, finalCD))
        finalBlobs.append((slotSignature, sigWrapperBlob))

        var superBlob = buildSuperBlob(finalBlobs)
        let paddingNeeded = alignedSigSize - superBlob.count
        guard paddingNeeded >= 0 else {
            throw LCSelfSignerError.signingFailed(
                "Final code signature for '\(target.identifier)' exceeded reserved size (\(superBlob.count) > \(alignedSigSize))."
            )
        }
        if paddingNeeded > 0 {
            superBlob.append(Data(repeating: 0, count: paddingNeeded))
        }

        try destHandle.seek(toOffset: UInt64(dataoff))
        try destHandle.write(contentsOf: superBlob)
        try destHandle.close()

        return UInt64(dataoff + alignedSigSize)
    }

    // MARK: - Streaming File I/O Helpers

    private static func readExact(from handle: FileHandle, at offset: UInt64, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        try handle.seek(toOffset: offset)
        var result = Data()
        result.reserveCapacity(count)
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                throw LCSelfSignerError.signingFailed("Unexpected EOF reading Mach-O data at offset \(offset).")
            }
            result.append(chunk)
        }
        return result
    }

    private static func copyRange(
        from source: FileHandle,
        offset: UInt64,
        length: UInt64,
        to destination: FileHandle
    ) throws {
        try source.seek(toOffset: offset)
        var remaining = length
        while remaining > 0 {
            try autoreleasepool {
                let toRead = Int(min(UInt64(streamChunkSize), remaining))
                guard let chunk = try source.read(upToCount: toRead), !chunk.isEmpty else {
                    throw LCSelfSignerError.signingFailed("Unexpected EOF while streaming Mach-O binary.")
                }
                try destination.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
        }
    }

    private static func writeZeroPadding(to handle: FileHandle, count: Int) throws {
        var remaining = count
        while remaining > 0 {
            let chunkLen = min(remaining, 65536)
            try handle.write(contentsOf: Data(repeating: 0, count: chunkLen))
            remaining -= chunkLen
        }
    }

    private static func isAllZeroRange(in handle: FileHandle, start: UInt64, end: UInt64) throws -> Bool {
        guard start <= end else { return false }
        if start == end { return true }
        try handle.seek(toOffset: start)
        var remaining = end - start
        while remaining > 0 {
            let allZero: Bool = try autoreleasepool {
                let toRead = Int(min(UInt64(65536), remaining))
                guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                    throw LCSelfSignerError.signingFailed("Unexpected EOF while checking trailing padding.")
                }
                remaining -= UInt64(chunk.count)
                return chunk.allSatisfy { $0 == 0 }
            }
            if !allZero { return false }
        }
        return true
    }

    private static func replaceSignedBinaryAtomically(tempURL: URL, targetURL: URL) throws {
        let fm = FileManager.default
        let existingPerms = (try? fm.attributesOfItem(atPath: targetURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        let targetPerms = existingPerms | 0o755
        try? fm.setAttributes([.posixPermissions: targetPerms], ofItemAtPath: tempURL.path)
        _ = try fm.replaceItemAt(targetURL, withItemAt: tempURL, backupItemName: nil, options: [])
        try? fm.setAttributes([.posixPermissions: targetPerms], ofItemAtPath: targetURL.path)
    }

    // MARK: - Code Signature Blob Builders

    private static func wrapBlob(magic: UInt32, payload: Data) -> Data {
        var out = Data(capacity: 8 + payload.count)
        appendUInt32BE(&out, magic)
        appendUInt32BE(&out, UInt32(payload.count + 8))
        out.append(payload)
        return out
    }

    private static func paddedReqData(_ raw: Data) -> Data {
        var out = Data(capacity: 4 + raw.count + 3)
        appendUInt32BE(&out, UInt32(raw.count))
        out.append(raw)
        let rem = out.count % 4
        if rem != 0 {
            out.append(Data(repeating: 0, count: 4 - rem))
        }
        return out
    }

    /// Designated Requirement:
    /// `identifier "<id>" and anchor apple generic and certificate leaf[subject.CN] = "<CN>" and certificate 1[field.1.2.840.113635.100.6.2.1] exists`
    private static func buildRequirementsBlob(identifier: String, commonName: String) -> Data {
        let wwdrOIDBytes = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x63, 0x64, 0x06, 0x02, 0x01])
        var expr = Data()
        appendUInt32BE(&expr, 1) // exprForm
        appendUInt32BE(&expr, 6); appendUInt32BE(&expr, 2) // opAnd, opIdent
        expr.append(paddedReqData(Data(identifier.utf8)))
        appendUInt32BE(&expr, 6); appendUInt32BE(&expr, 15) // opAnd, opAppleGenericAnchor
        appendUInt32BE(&expr, 6); appendUInt32BE(&expr, 11); appendUInt32BE(&expr, 0) // opAnd, opCertField(leaf)
        expr.append(paddedReqData(Data("subject.CN".utf8)))
        appendUInt32BE(&expr, 1) // matchEqual
        expr.append(paddedReqData(Data(commonName.utf8)))
        appendUInt32BE(&expr, 14); appendUInt32BE(&expr, 1) // opCertGeneric(slot 1)
        expr.append(paddedReqData(wwdrOIDBytes))
        appendUInt32BE(&expr, 0) // matchExists

        let inner = wrapBlob(magic: csMagicRequirement, payload: expr)
        var reqSet = Data(capacity: 20 + inner.count)
        appendUInt32BE(&reqSet, csMagicRequirements)
        appendUInt32BE(&reqSet, UInt32(20 + inner.count))
        appendUInt32BE(&reqSet, 1) // count
        appendUInt32BE(&reqSet, 3) // kSecDesignatedRequirementType
        appendUInt32BE(&reqSet, 20) // offset
        reqSet.append(inner)
        return reqSet
    }

    private static func buildCodeDirectory(
        identifier: String,
        teamID: String,
        codeLimit: UInt32,
        specialHashes: [UInt32: Data],
        pageCount: Int,
        pageHashesData: Data,
        execBase: UInt64,
        execLimit: UInt64,
        execFlags: UInt64
    ) -> Data {
        let identBytes = Data(identifier.utf8) + Data([0])
        let teamBytes = teamID.isEmpty ? Data() : (Data(teamID.utf8) + Data([0]))
        let highestSpecial = Int(specialHashes.keys.max() ?? 0)
        let headerSize = 0x58
        let teamOffset = teamID.isEmpty ? 0 : (headerSize + identBytes.count)
        let hashOffset = headerSize + identBytes.count + teamBytes.count + highestSpecial * 32
        let totalLength = hashOffset + pageCount * 32

        var cd = Data(capacity: totalLength)
        appendUInt32BE(&cd, csMagicCodeDirectory)
        appendUInt32BE(&cd, UInt32(totalLength))
        appendUInt32BE(&cd, 0x00020400) // version 2.4 (execSeg fields)
        appendUInt32BE(&cd, 0) // flags
        appendUInt32BE(&cd, UInt32(hashOffset))
        appendUInt32BE(&cd, UInt32(headerSize)) // identOffset
        appendUInt32BE(&cd, UInt32(highestSpecial))
        appendUInt32BE(&cd, UInt32(pageCount))
        appendUInt32BE(&cd, codeLimit)
        cd.append(contentsOf: [32, 2, 0, pageShift]) // hashSize=32, hashType=SHA256(2), platform=0, pageSize=14
        appendUInt32BE(&cd, 0) // spare2
        appendUInt32BE(&cd, 0) // scatterOffset
        appendUInt32BE(&cd, UInt32(teamOffset))
        appendUInt32BE(&cd, 0) // spare3
        appendUInt64BE(&cd, 0) // codeLimit64
        appendUInt64BE(&cd, execBase)
        appendUInt64BE(&cd, execLimit)
        appendUInt64BE(&cd, execFlags)

        cd.append(identBytes)
        cd.append(teamBytes)

        let zeroHash = Data(repeating: 0, count: 32)
        if highestSpecial > 0 {
            for slot in stride(from: highestSpecial, through: 1, by: -1) {
                cd.append(specialHashes[UInt32(slot)] ?? zeroHash)
            }
        }
        cd.append(pageHashesData)
        return cd
    }

    private static func buildSuperBlob(_ blobs: [(slot: UInt32, payload: Data)]) -> Data {
        let sorted = blobs.sorted { $0.slot < $1.slot }
        let indexSize = 12 + 8 * sorted.count
        let bodySize = sorted.reduce(0) { $0 + $1.payload.count }

        var out = Data(capacity: indexSize + bodySize)
        appendUInt32BE(&out, csMagicEmbeddedSignature)
        appendUInt32BE(&out, UInt32(indexSize + bodySize))
        appendUInt32BE(&out, UInt32(sorted.count))

        var currentOffset = indexSize
        for item in sorted {
            appendUInt32BE(&out, item.slot)
            appendUInt32BE(&out, UInt32(currentOffset))
            currentOffset += item.payload.count
        }
        for item in sorted {
            out.append(item.payload)
        }
        return out
    }

    // MARK: - CMS SignedData (PKCS#7 Detached Signature)

    private static func buildCMSSignedData(
        codeDirectory: Data,
        identity: SigningIdentity,
        signingDate: Date,
        performSign: Bool
    ) throws -> Data {
        let cdDigest = sha256(codeDirectory)
        let issuerAndSerial = DERCodec.sequence([identity.issuerDER, identity.serialDER])

        let cdHashPlist = try PropertyListSerialization.data(
            fromPropertyList: ["cdhashes": [Data(cdDigest.prefix(20))]],
            format: .xml,
            options: 0
        )

        let sha256Alg = DERCodec.algorithmIdentifier("2.16.840.1.101.3.4.2.1")
        let rsaAlg = DERCodec.algorithmIdentifier("1.2.840.113549.1.1.1")

        let attributes = [
            DERCodec.attribute("1.2.840.113549.1.9.3", values: [DERCodec.oid("1.2.840.113549.1.7.1")]),
            DERCodec.attribute("1.2.840.113549.1.9.5", values: [DERCodec.utcTime(signingDate)]),
            DERCodec.attribute("1.2.840.113549.1.9.4", values: [DERCodec.octetString(cdDigest)]),
            DERCodec.attribute(
                "1.2.840.113635.100.9.2",
                values: [DERCodec.sequence([DERCodec.oid("2.16.840.1.101.3.4.2.1"), DERCodec.octetString(cdDigest)])]
            ),
            DERCodec.attribute("1.2.840.113635.100.9.1", values: [DERCodec.octetString(cdHashPlist)])
        ].sorted { $0.lexicographicallyPrecedes($1) }

        let signedAttrsForDigest = DERCodec.setOf(attributes)
        let signatureBytes: Data
        if performSign {
            signatureBytes = try identity.rsaSignSHA256(signedAttrsForDigest)
        } else {
            signatureBytes = Data(repeating: 0, count: identity.rsaBlockSize)
        }

        let joinedAttrs = attributes.reduce(into: Data()) { $0.append($1) }
        let signerInfo = DERCodec.sequence([
            DERCodec.integer(1),
            issuerAndSerial,
            sha256Alg,
            DERCodec.contextConstructed(0, joinedAttrs),
            rsaAlg,
            DERCodec.octetString(signatureBytes)
        ])

        let certChain = [identity.leafCertDER, SigningIdentity.appleWWDRG3DER]
            .sorted { $0.lexicographicallyPrecedes($1) }
        let joinedCerts = certChain.reduce(into: Data()) { $0.append($1) }

        let signedData = DERCodec.sequence([
            DERCodec.integer(1),
            DERCodec.setOf([sha256Alg]),
            DERCodec.sequence([DERCodec.oid("1.2.840.113549.1.7.1")]),
            DERCodec.contextConstructed(0, joinedCerts),
            DERCodec.setOf([signerInfo])
        ])

        return DERCodec.sequence([
            DERCodec.oid("1.2.840.113549.1.7.2"),
            DERCodec.contextConstructed(0, signedData)
        ])
    }

    // MARK: - Low-Level Helpers

    private static func isEntitlementTrue(_ value: Any?) -> Bool {
        guard let value else { return false }
        let obj: AnyObject = value as AnyObject
        if CFGetTypeID(obj) == CFBooleanGetTypeID() {
            return (value as? Bool) ?? false
        }
        return false
    }

    private static func sha256(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        let lo = UInt64(readUInt32LE(data, at: offset))
        let hi = UInt64(readUInt32LE(data, at: offset + 4))
        return lo | (hi << 32)
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func writeUInt32LE(_ data: inout Data, _ value: UInt32, at offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
        data[offset + 2] = UInt8((value >> 16) & 0xFF)
        data[offset + 3] = UInt8((value >> 24) & 0xFF)
    }

    private static func writeUInt64LE(_ data: inout Data, _ value: UInt64, at offset: Int) {
        writeUInt32LE(&data, UInt32(value & 0xFFFFFFFF), at: offset)
        writeUInt32LE(&data, UInt32((value >> 32) & 0xFFFFFFFF), at: offset + 4)
    }

    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendUInt64BE(_ data: inout Data, _ value: UInt64) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
}

// MARK: - Minimal Strict DER Encoder & X.509 Parser

private enum DERCodec {
    struct TLV {
        let tag: UInt8
        let raw: Data
        let content: Data
    }

    struct CertInfo {
        let serialRaw: Data
        let serialContent: Data
        let issuerRaw: Data
        let subjectRaw: Data
        let commonName: String?
    }

    static func lengthBytes(_ length: Int) -> Data {
        if length < 0x80 {
            return Data([UInt8(length)])
        }
        var value = length
        var bytes: [UInt8] = []
        while value > 0 {
            bytes.append(UInt8(value & 0xFF))
            value >>= 8
        }
        bytes.reverse()
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data(capacity: 1 + 5 + content.count)
        out.append(tag)
        out.append(lengthBytes(content.count))
        out.append(content)
        return out
    }

    static func sequence(_ parts: [Data]) -> Data {
        let joined = parts.reduce(into: Data()) { $0.append($1) }
        return tlv(0x30, joined)
    }

    static func setOf(_ parts: [Data]) -> Data {
        let joined = parts.reduce(into: Data()) { $0.append($1) }
        return tlv(0x31, joined)
    }

    static func contextConstructed(_ tagNumber: UInt8, _ content: Data) -> Data {
        tlv(0xA0 | tagNumber, content)
    }

    static func integer(_ value: Int64) -> Data {
        guard value >= 0 else {
            return tlv(0x02, Data([0x00]))
        }
        var v = UInt64(value)
        var bytes: [UInt8] = []
        if v == 0 {
            bytes = [0x00]
        } else {
            while v > 0 {
                bytes.append(UInt8(v & 0xFF))
                v >>= 8
            }
            bytes.reverse()
            if let first = bytes.first, (first & 0x80) != 0 {
                bytes.insert(0x00, at: 0)
            }
        }
        return tlv(0x02, Data(bytes))
    }

    static func oid(_ dotted: String) -> Data {
        let comps = dotted.split(separator: ".").compactMap { UInt64($0) }
        guard comps.count >= 2 else { return tlv(0x06, Data()) }
        var body = Data([UInt8(comps[0] * 40 + comps[1])])
        for comp in comps.dropFirst(2) {
            var v = comp
            var chunk: [UInt8] = [UInt8(v & 0x7F)]
            v >>= 7
            while v > 0 {
                chunk.append(0x80 | UInt8(v & 0x7F))
                v >>= 7
            }
            chunk.reverse()
            body.append(contentsOf: chunk)
        }
        return tlv(0x06, body)
    }

    static func null() -> Data {
        Data([0x05, 0x00])
    }

    static func utf8String(_ string: String) -> Data {
        tlv(0x0C, Data(string.utf8))
    }

    static func octetString(_ data: Data) -> Data {
        tlv(0x04, data)
    }

    static func utcTime(_ date: Date) -> Data {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let yr = (c.year ?? 2026) % 100
        let formatted = String(
            format: "%02d%02d%02d%02d%02d%02dZ",
            yr,
            c.month ?? 1,
            c.day ?? 1,
            c.hour ?? 0,
            c.minute ?? 0,
            c.second ?? 0
        )
        return tlv(0x17, Data(formatted.utf8))
    }

    static func algorithmIdentifier(_ oidString: String) -> Data {
        sequence([oid(oidString), null()])
    }

    static func attribute(_ oidString: String, values: [Data]) -> Data {
        sequence([oid(oidString), setOf(values)])
    }

    // MARK: - Apple CoreEntitlements Slot 7 DER (`0x70` APPLICATION 16 / `0xB0` CONTEXT 16)

    static func encodeCoreEntitlements(_ dict: [String: Any]) throws -> Data {
        let entries = try encodeCoreEntries(dict)
        return tlv(0x70, integer(1) + tlv(0xB0, entries))
    }

    private static func encodeCoreEntries(_ dict: [String: Any]) throws -> Data {
        let sortedKeys = dict.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var out = Data()
        for key in sortedKeys {
            guard let val = dict[key] else { continue }
            let encodedVal = try encodeCoreValue(val)
            out.append(sequence([utf8String(key), encodedVal]))
        }
        return out
    }

    private static func encodeCoreValue(_ value: Any) throws -> Data {
        let obj: AnyObject = value as AnyObject
        if CFGetTypeID(obj) == CFBooleanGetTypeID() {
            let b = (value as? Bool) ?? false
            return tlv(0x01, Data([b ? 0xFF : 0x00]))
        }
        if let str = value as? String {
            return utf8String(str)
        }
        if let num = value as? NSNumber {
            let intVal = num.int64Value
            guard intVal >= 0 else {
                throw LCSelfSignerError.signingFailed("Negative integer entitlement values are not supported in DER encoding.")
            }
            return integer(intVal)
        }
        if let data = value as? Data {
            return octetString(data)
        }
        if let array = value as? [Any] {
            var items = Data()
            for element in array {
                items.append(try encodeCoreValue(element))
            }
            return tlv(0x30, items)
        }
        if let dict = value as? [String: Any] {
            return tlv(0xB0, try encodeCoreEntries(dict))
        }
        throw LCSelfSignerError.signingFailed("Unsupported entitlement value type '\(type(of: value))' for CoreEntitlements DER.")
    }

    // MARK: - Minimal X.509 & CMS BER/DER Reader

    static func parseCertificateInfo(_ der: Data) throws -> CertInfo {
        let (cert, _) = try readTLV(der, offset: 0)
        let certParts = try readChildren(cert.content)
        guard certParts.count >= 3 else {
            throw LCSelfSignerError.signingFailed("Invalid X.509 certificate structure.")
        }
        let tbs = try readChildren(certParts[0].content)
        let idxOffset = (!tbs.isEmpty && tbs[0].tag == 0xA0) ? 1 : 0
        guard tbs.count >= idxOffset + 6 else {
            throw LCSelfSignerError.signingFailed("Truncated X.509 TBSCertificate.")
        }

        let serialRaw = tbs[idxOffset].raw
        let serialContent = tbs[idxOffset].content
        let issuerRaw = tbs[idxOffset + 2].raw
        let subjectRaw = tbs[idxOffset + 4].raw
        let cn = extractNameAttribute(fromNameDER: subjectRaw, oidString: "2.5.4.3")
        return CertInfo(
            serialRaw: serialRaw,
            serialContent: serialContent,
            issuerRaw: issuerRaw,
            subjectRaw: subjectRaw,
            commonName: cn
        )
    }

    static func extractLeafCertificateSerial(fromCMS cmsData: Data) -> String? {
        guard !cmsData.isEmpty else { return nil }
        guard let (contentInfo, _) = try? readBERTLV(cmsData, offset: 0),
              contentInfo.tag == 0x30,
              let ciChildren = try? readBERChildren(contentInfo.content),
              ciChildren.count >= 2,
              ciChildren[0].raw == oid("1.2.840.113549.1.7.2"),
              ciChildren[1].tag == 0xA0,
              let explicitContent = try? readBERChildren(ciChildren[1].content),
              let signedDataTLV = explicitContent.first,
              signedDataTLV.tag == 0x30,
              let sdChildren = try? readBERChildren(signedDataTLV.content),
              sdChildren.count >= 4 else {
            return nil
        }

        // 1. Inspect SignerInfo (last SET 0x31 in SignedData) for IssuerAndSerialNumber.
        var signerSerialRaw: Data?
        var signerSerialContent: Data?
        if let signerInfosTLV = sdChildren.last(where: { $0.tag == 0x31 }),
           let signerInfos = try? readBERChildren(signerInfosTLV.content),
           let firstSigner = signerInfos.first,
           firstSigner.tag == 0x30,
           let siFields = try? readBERChildren(firstSigner.content),
           siFields.count >= 2,
           siFields[1].tag == 0x30,
           let iasFields = try? readBERChildren(siFields[1].content),
           iasFields.count >= 2,
           iasFields[1].tag == 0x02 {
            signerSerialRaw = iasFields[1].raw
            signerSerialContent = iasFields[1].content
        }

        // 2. Parse certificates [0] IMPLICIT CertificateSet (tag 0xA0).
        struct CandidateCert {
            let der: Data
            let info: CertInfo
        }
        var candidates: [CandidateCert] = []
        if let certsTLV = sdChildren.first(where: { $0.tag == 0xA0 }),
           let certTLVs = try? readBERChildren(certsTLV.content) {
            for certTLV in certTLVs where certTLV.tag == 0x30 {
                if let info = try? parseCertificateInfo(certTLV.raw) {
                    candidates.append(CandidateCert(der: certTLV.raw, info: info))
                }
            }
        }

        func formatSerial(certDER: Data?, fallbackIntegerContent: Data?) -> String? {
            if let certDER,
               let secCert = SecCertificateCreateWithData(nil, certDER as CFData) {
                var cfError: Unmanaged<CFError>?
                if let serialData = SecCertificateCopySerialNumberData(secCert, &cfError) as Data?,
                   !serialData.isEmpty {
                    return serialData.map { String(format: "%02X", $0) }.joined()
                }
                _ = cfError?.takeRetainedValue()
            }
            guard let raw = fallbackIntegerContent, !raw.isEmpty else { return nil }
            let trimmed = raw.drop(while: { $0 == 0x00 })
            let bytes = trimmed.isEmpty ? Data([0x00]) : Data(trimmed)
            return bytes.map { String(format: "%02X", $0) }.joined()
        }

        // 2a. Match exact leaf certificate referenced by SignerInfo.
        if let targetSerialRaw = signerSerialRaw {
            if let matched = candidates.first(where: { $0.info.serialRaw == targetSerialRaw }) {
                return formatSerial(certDER: matched.der, fallbackIntegerContent: matched.info.serialContent)
            }
            return formatSerial(certDER: nil, fallbackIntegerContent: signerSerialContent)
        }

        // 2b. Fallback: locate leaf certificate by chain topology (subject is not any cert's issuer).
        if !candidates.isEmpty {
            let allIssuers = Set(candidates.map(\.info.issuerRaw))
            let leaf = candidates.first(where: { !allIssuers.contains($0.info.subjectRaw) })
                ?? candidates.first
            if let leaf {
                return formatSerial(certDER: leaf.der, fallbackIntegerContent: leaf.info.serialContent)
            }
        }

        return nil
    }

    private static func readBERTLV(_ data: Data, offset: Int) throws -> (TLV, Int) {
        guard offset + 2 <= data.count else {
            throw LCSelfSignerError.signingFailed("Truncated ASN.1 element.")
        }
        let tag = data[offset]
        let lenByte = data[offset + 1]
        if lenByte == 0x80 {
            guard (tag & 0x20) != 0 else {
                throw LCSelfSignerError.signingFailed("Indefinite length on primitive ASN.1 tag.")
            }
            var cursor = offset + 2
            while cursor + 2 <= data.count {
                if data[cursor] == 0x00 && data[cursor + 1] == 0x00 {
                    let content = data.subdata(in: (offset + 2)..<cursor)
                    let raw = data.subdata(in: offset..<(cursor + 2))
                    return (TLV(tag: tag, raw: raw, content: content), cursor + 2)
                }
                let (_, next) = try readBERTLV(data, offset: cursor)
                guard next > cursor else {
                    throw LCSelfSignerError.signingFailed("ASN.1 parser did not advance.")
                }
                cursor = next
            }
            throw LCSelfSignerError.signingFailed("Unterminated indefinite-length ASN.1 element.")
        }
        return try readTLV(data, offset: offset)
    }

    private static func readBERChildren(_ content: Data) throws -> [TLV] {
        var result: [TLV] = []
        var cursor = 0
        while cursor < content.count {
            let (tlv, next) = try readBERTLV(content, offset: cursor)
            result.append(tlv)
            cursor = next
        }
        return result
    }

    private static func extractNameAttribute(fromNameDER nameDER: Data, oidString: String) -> String? {
        let targetOID = oid(oidString)
        guard let (nameTLV, _) = try? readTLV(nameDER, offset: 0),
              let rdns = try? readChildren(nameTLV.content) else {
            return nil
        }
        for rdn in rdns {
            guard let atvs = try? readChildren(rdn.content) else { continue }
            for atv in atvs {
                guard let kv = try? readChildren(atv.content), kv.count == 2 else { continue }
                if kv[0].raw == targetOID {
                    return String(decoding: kv[1].content, as: UTF8.self)
                }
            }
        }
        return nil
    }

    private static func readTLV(_ data: Data, offset: Int) throws -> (TLV, Int) {
        guard offset + 2 <= data.count else {
            throw LCSelfSignerError.signingFailed("Truncated DER element.")
        }
        let tag = data[offset]
        let lenByte = data[offset + 1]
        let contentLen: Int
        let headerLen: Int
        if (lenByte & 0x80) == 0 {
            contentLen = Int(lenByte)
            headerLen = 2
        } else {
            let numOctets = Int(lenByte & 0x7F)
            guard numOctets > 0, numOctets <= 4, offset + 2 + numOctets <= data.count else {
                throw LCSelfSignerError.signingFailed("Invalid DER length encoding.")
            }
            var acc = 0
            for i in 0..<numOctets {
                acc = (acc << 8) | Int(data[offset + 2 + i])
            }
            contentLen = acc
            headerLen = 2 + numOctets
        }
        let end = offset + headerLen + contentLen
        guard end <= data.count else {
            throw LCSelfSignerError.signingFailed("DER element extends past buffer.")
        }
        let raw = data.subdata(in: offset..<end)
        let content = data.subdata(in: (offset + headerLen)..<end)
        return (TLV(tag: tag, raw: raw, content: content), end)
    }

    private static func readChildren(_ content: Data) throws -> [TLV] {
        var result: [TLV] = []
        var cursor = 0
        while cursor < content.count {
            let (tlv, next) = try readTLV(content, offset: cursor)
            result.append(tlv)
            cursor = next
        }
        return result
    }
}
