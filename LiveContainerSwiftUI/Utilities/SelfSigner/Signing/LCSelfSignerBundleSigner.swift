//
//  LCSelfSignerBundleSigner.swift
//  LiveContainerSwiftUI
//
//  Self-contained native Swift 6 Mach-O, .app/.appex bundle, and .ipa code signer.
//  Orchestrates IPA inspection, bundle discovery, bottom-up signing, and PKCS#12
//  signing identity loading.
//

import Foundation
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

    internal static func relativePath(of child: URL, inside parent: URL) -> String? {
        let parentPath = parent.standardizedFileURL.path
        let childPath = child.standardizedFileURL.path
        let prefix = parentPath.hasSuffix("/") ? parentPath : parentPath + "/"
        guard childPath.hasPrefix(prefix) else { return nil }
        return String(childPath.dropFirst(prefix.count))
    }
}

// MARK: - Signing Identity (PKCS#12)

internal struct SigningIdentity {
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
}
