//
//  LCToolchainInspection.swift
//  LiveContainerSwiftUI
//
//  On-device LCToolchain.framework discovery, inspection models, AMFI-safe
//  Mach-O & code-signature verification, plugin inventory, and metadata reading.
//

import Darwin
import Foundation
import MachO

// MARK: - Public Contract Models

enum LCToolchainInstallLocation: String, Codable, Sendable {
    case embedded, downloaded, custom, notInstalled
}

enum LCToolchainSignatureState: String, Codable, Sendable {
    case embeddedTrusted, signedValid, unsignedOrInvalid, unknown
}

struct LCToolchainInspection: Sendable {
    let location: LCToolchainInstallLocation
    let frameworkPath: String?
    let binaryPath: String?
    let signatureState: LCToolchainSignatureState
    let swiftTag: String?
    let builtWithSDKVersion: String?
    let hasSwiftFrontend: Bool
    let hasClang: Bool
    let hasLinker: Bool
    let macroPluginCount: Int
    let hasInProcessPluginServer: Bool
    let hasMacroOSCompat: Bool
    let hasResourceDir: Bool
    let hasCompilerRT: Bool
    let diskBytes: Int64
    let issues: [String]
    let summary: String

    var isReadyForOnDeviceBuild: Bool {
        binaryPath != nil &&
        hasSwiftFrontend &&
        hasLinker &&
        (signatureState == .embeddedTrusted || signatureState == .signedValid)
    }
}

extension LCToolchainManager {
    // MARK: - Static Inspection & Signature Safety (Nonisolated)

    nonisolated static func inspectToolchain(customPath: String? = nil) -> LCToolchainInspection {
        let fm = FileManager.default
        let resolved = resolveToolchainCandidate(customPath: customPath, fileManager: fm)

        guard let resolved else {
            return LCToolchainInspection(
                location: .notInstalled,
                frameworkPath: nil,
                binaryPath: nil,
                signatureState: .unknown,
                swiftTag: nil,
                builtWithSDKVersion: nil,
                hasSwiftFrontend: false,
                hasClang: false,
                hasLinker: false,
                macroPluginCount: 0,
                hasInProcessPluginServer: false,
                hasMacroOSCompat: false,
                hasResourceDir: false,
                hasCompilerRT: false,
                diskBytes: 0,
                issues: [
                    "On-Device Toolchain (LCToolchain.framework) is not installed. Download a release or import a local archive in Builder → Settings → Toolchain."
                ],
                summary: "Not installed"
            )
        }

        let binaryURL = resolved.binaryURL
        let frameworkURL = resolved.frameworkURL
        let toolchainDir = binaryURL.deletingLastPathComponent()

        var issues: [String] = []
        let metadata = readFrameworkMetadata(in: toolchainDir, fileManager: fm)

        let pluginInventory = inspectPlugins(in: toolchainDir, fileManager: fm)
        let resourceDirPath = resolveResourceDirPath(toolchainDir: toolchainDir)
        let hasResourceDir = resourceDirPath != nil
        let hasCompilerRT = detectCompilerRT(in: toolchainDir, fileManager: fm)
        let diskBytes = directoryOrFileByteSize(at: frameworkURL, fileManager: fm)

        // Check Mach-O validity & code signature BEFORE any dlopen()!
        let signatureState: LCToolchainSignatureState
        let validMachO = isValidArm64MachO(at: binaryURL)
        if !validMachO {
            signatureState = .unsignedOrInvalid
            issues.append("Toolchain binary '\(binaryURL.lastPathComponent)' is not a valid arm64 Mach-O.")
        } else if resolved.location == .embedded {
            signatureState = .embeddedTrusted
        } else {
            let sigCheck = verifyExternalSignatures(
                binaryURL: binaryURL,
                pluginURLs: pluginInventory.allDylibURLs
            )
            signatureState = sigCheck.state
            issues.append(contentsOf: sigCheck.issues)
        }

        // CRITICAL AMFI SAFETY: Only call dlopen/dlsym when embedded or signature-verified!
        var hasSwiftFrontend = false
        var hasClang = false
        var hasLinker = false

        if validMachO && (signatureState == .embeddedTrusted || signatureState == .signedValid) {
            if let handle = dlopen(binaryURL.path, RTLD_LAZY | RTLD_LOCAL | RTLD_NODELETE) {
                hasSwiftFrontend = dlsym(handle, "otc_frontend") != nil
                hasClang = dlsym(handle, "otc_clang") != nil
                hasLinker = dlsym(handle, "otc_link") != nil
                if !hasSwiftFrontend {
                    issues.append("Toolchain binary does not export 'otc_frontend'.")
                }
                if !hasLinker {
                    issues.append("Toolchain binary does not export 'otc_link'.")
                }
            } else {
                let dlErr = dlerror().map { String(cString: $0) } ?? "Unknown dlopen error"
                issues.append("Failed to probe toolchain binary with dlopen: \(dlErr)")
            }
        }

        if !hasResourceDir {
            issues.append("ResourceDir/clang/include not found; C/ObjC standard headers may be incomplete.")
        }
        if !hasCompilerRT {
            issues.append("Compiler runtime (libclang_rt.ios.a / .lzfse) not found in ResourceDir.")
        }

        let summary: String
        switch (resolved.location, signatureState) {
        case (.embedded, .embeddedTrusted):
            summary = hasSwiftFrontend && hasLinker
                ? "Embedded in app bundle (ready)"
                : "Embedded in app bundle (missing compiler symbols)"
        case (.downloaded, .signedValid):
            summary = hasSwiftFrontend && hasLinker
                ? "Installed & P12-signed (ready)"
                : "Installed & signed (missing compiler symbols)"
        case (.custom, .signedValid):
            summary = hasSwiftFrontend && hasLinker
                ? "Custom path & P12-signed (ready)"
                : "Custom path (missing compiler symbols)"
        case (_, .unsignedOrInvalid):
            summary = "Installed, but needs P12 code signing before builds"
        default:
            summary = "Installed (status unknown)"
        }

        return LCToolchainInspection(
            location: resolved.location,
            frameworkPath: frameworkURL.path,
            binaryPath: binaryURL.path,
            signatureState: signatureState,
            swiftTag: metadata.swiftTag,
            builtWithSDKVersion: metadata.builtWithSDKVersion,
            hasSwiftFrontend: hasSwiftFrontend,
            hasClang: hasClang,
            hasLinker: hasLinker,
            macroPluginCount: pluginInventory.macroPluginCount,
            hasInProcessPluginServer: pluginInventory.hasInProcessPluginServer,
            hasMacroOSCompat: pluginInventory.hasMacroOSCompat,
            hasResourceDir: hasResourceDir,
            hasCompilerRT: hasCompilerRT,
            diskBytes: diskBytes,
            issues: issues,
            summary: summary
        )
    }

    /// Lightweight AMFI safety check called by `LCOnDeviceToolchainAdapter` right before `dlopen()`.
    nonisolated static func verifyExternalToolchainReadyForDlopen(binaryPath: String) -> (ok: Bool, reason: String?) {
        let fm = FileManager.default
        let binaryURL = URL(fileURLWithPath: binaryPath)

        if isInsideMainBundle(url: binaryURL) {
            return (true, nil)
        }

        guard isValidArm64MachO(at: binaryURL) else {
            return (false, "On-device toolchain binary '\(binaryURL.lastPathComponent)' is not a valid arm64 Mach-O.")
        }

        let toolchainDir = binaryURL.deletingLastPathComponent()
        let plugins = inspectPlugins(in: toolchainDir, fileManager: fm)
        let check = verifyExternalSignatures(binaryURL: binaryURL, pluginURLs: plugins.allDylibURLs)
        if check.state == .signedValid {
            return (true, nil)
        }

        let hasCert = (LCUtils.certificateData()?.isEmpty == false)
        let detail = check.issues.first ?? "Code signature is missing or invalid."
        if hasCert {
            return (false, "\(detail) Open Builder → Settings → Toolchain and tap Re-Sign with P12 before building.")
        } else {
            return (false, "\(detail) Import a P12 signing certificate in LiveContainer Settings, then open Builder → Settings → Toolchain and tap Re-Sign with P12.")
        }
    }

    // MARK: - Private Helpers

    private struct ResolvedCandidate: Sendable {
        let location: LCToolchainInstallLocation
        let frameworkURL: URL
        let binaryURL: URL
    }

    struct PluginInventory: Sendable {
        let allDylibURLs: [URL]
        let macroPluginCount: Int
        let hasInProcessPluginServer: Bool
        let hasMacroOSCompat: Bool
    }

    private struct FrameworkMetadata: Sendable {
        let swiftTag: String?
        let builtWithSDKVersion: String?
    }

    private nonisolated static func resolveToolchainCandidate(
        customPath: String?,
        fileManager fm: FileManager
    ) -> ResolvedCandidate? {
        if let rawCustom = customPath?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCustom.isEmpty {
            let customURL = URL(fileURLWithPath: rawCustom)
            if let resolved = resolveFromExplicitURL(customURL, defaultLocation: .custom, fileManager: fm) {
                return resolved
            }
        }

        // 1. Embedded inside Bundle.main
        var embeddedCandidates: [URL] = []
        if let privateFrameworks = Bundle.main.privateFrameworksURL {
            embeddedCandidates.append(privateFrameworks.appendingPathComponent("LCToolchain.framework/LCToolchain"))
            embeddedCandidates.append(privateFrameworks.appendingPathComponent("libToolchainKit.dylib"))
        }
        let bundleFrameworks = Bundle.main.bundleURL.appendingPathComponent("Frameworks", isDirectory: true)
        embeddedCandidates.append(bundleFrameworks.appendingPathComponent("LCToolchain.framework/LCToolchain"))
        embeddedCandidates.append(bundleFrameworks.appendingPathComponent("libToolchainKit.dylib"))

        for candidate in embeddedCandidates {
            if let resolved = resolveFromExplicitURL(candidate, defaultLocation: .embedded, fileManager: fm) {
                return resolved
            }
        }

        // 2. Managed download directory: Application Support/Toolchain
        let managedDir = managedToolchainDirectory
        let downloadedCandidates = [
            managedDir.appendingPathComponent("LCToolchain.framework/LCToolchain"),
            managedDir.appendingPathComponent("libToolchainKit.dylib")
        ]
        for candidate in downloadedCandidates {
            if let resolved = resolveFromExplicitURL(candidate, defaultLocation: .downloaded, fileManager: fm) {
                return resolved
            }
        }

        // 3. Documents/StudioToolchain
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            let docsToolchain = docs.appendingPathComponent("StudioToolchain", isDirectory: true)
            let docCandidates = [
                docsToolchain.appendingPathComponent("LCToolchain.framework/LCToolchain"),
                docsToolchain.appendingPathComponent("libToolchainKit.dylib")
            ]
            for candidate in docCandidates {
                if let resolved = resolveFromExplicitURL(candidate, defaultLocation: .custom, fileManager: fm) {
                    return resolved
                }
            }
        }

        return nil
    }

    private nonisolated static func resolveFromExplicitURL(
        _ url: URL,
        defaultLocation: LCToolchainInstallLocation,
        fileManager fm: FileManager
    ) -> ResolvedCandidate? {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }

        let binaryURL: URL
        let frameworkURL: URL
        if isDir.boolValue {
            let nested = url.appendingPathComponent("LCToolchain")
            var nestedIsDir: ObjCBool = false
            guard fm.fileExists(atPath: nested.path, isDirectory: &nestedIsDir), !nestedIsDir.boolValue else {
                return nil
            }
            binaryURL = nested
            frameworkURL = url
        } else {
            binaryURL = url
            let parent = url.deletingLastPathComponent()
            frameworkURL = parent.pathExtension.lowercased() == "framework" ? parent : url
        }

        let location: LCToolchainInstallLocation = isInsideMainBundle(url: binaryURL) ? .embedded : defaultLocation
        return ResolvedCandidate(location: location, frameworkURL: frameworkURL, binaryURL: binaryURL)
    }

    private nonisolated static func isInsideMainBundle(url: URL) -> Bool {
        let bundlePath = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = bundlePath.hasSuffix("/") ? bundlePath : bundlePath + "/"
        let targetPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        return targetPath.hasPrefix(prefix)
    }

    private nonisolated static func verifyExternalSignatures(
        binaryURL: URL,
        pluginURLs: [URL]
    ) -> (state: LCToolchainSignatureState, issues: [String]) {
        var issues: [String] = []
        let mainValid = binaryURL.path.withCString { checkCodeSignature($0) }
        if !mainValid {
            issues.append("Main binary '\(binaryURL.lastPathComponent)' is unsigned or has an invalid code signature (AMFI would terminate dlopen).")
        }

        var unsignedPlugins: [String] = []
        for pluginURL in pluginURLs {
            let valid = pluginURL.path.withCString { checkCodeSignature($0) }
            if !valid {
                unsignedPlugins.append(pluginURL.lastPathComponent)
            }
        }
        if !unsignedPlugins.isEmpty {
            let preview = unsignedPlugins.prefix(3).joined(separator: ", ")
            let suffix = unsignedPlugins.count > 3 ? " (+\(unsignedPlugins.count - 3) more)" : ""
            issues.append("Plugin dylibs need P12 code signing: \(preview)\(suffix).")
        }

        if mainValid && unsignedPlugins.isEmpty {
            return (.signedValid, issues)
        }
        return (.unsignedOrInvalid, issues)
    }

    nonisolated static func inspectPlugins(in toolchainDir: URL, fileManager fm: FileManager) -> PluginInventory {
        let pluginsDir = toolchainDir.appendingPathComponent("Plugins", isDirectory: true)
        guard let entries = try? fm.contentsOfDirectory(
            at: pluginsDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return PluginInventory(
                allDylibURLs: [],
                macroPluginCount: 0,
                hasInProcessPluginServer: false,
                hasMacroOSCompat: false
            )
        }

        let dylibs = entries
            .filter { url in
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return vals?.isRegularFile == true
                    && vals?.isSymbolicLink != true
                    && url.pathExtension.lowercased() == "dylib"
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let hasServer = dylibs.contains { $0.lastPathComponent == "libSwiftInProcPluginServer.dylib" }
        let hasCompat = dylibs.contains { $0.lastPathComponent == "libMacroOSCompat.dylib" }
        let macroPlugins = dylibs.filter {
            let name = $0.lastPathComponent
            return name != "libSwiftInProcPluginServer.dylib" && name != "libMacroOSCompat.dylib"
        }

        return PluginInventory(
            allDylibURLs: dylibs,
            macroPluginCount: macroPlugins.count,
            hasInProcessPluginServer: hasServer,
            hasMacroOSCompat: hasCompat
        )
    }

    private nonisolated static func detectCompilerRT(in toolchainDir: URL, fileManager fm: FileManager) -> Bool {
        let resourceDir = toolchainDir.appendingPathComponent("ResourceDir", isDirectory: true)
        let candidates = [
            resourceDir.appendingPathComponent("libclang_rt.ios.a"),
            resourceDir.appendingPathComponent("libclang_rt.ios.a.lzfse"),
            resourceDir.appendingPathComponent("clang/lib/darwin/libclang_rt.ios.a")
        ]
        return candidates.contains { url in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
    }

    private nonisolated static func readFrameworkMetadata(in toolchainDir: URL, fileManager fm: FileManager) -> FrameworkMetadata {
        var swiftTag: String?
        var sdkVersion: String?

        let plistURL = toolchainDir.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            swiftTag = firstNonEmptyString(in: plist, keys: [
                "LCSwiftTag", "SwiftTag", "LCToolchainSwiftTag", "CFBundleShortVersionString", "CFBundleVersion"
            ])
            sdkVersion = firstNonEmptyString(in: plist, keys: [
                "LCBuiltWithSDKVersion", "BuiltWithSDKVersion", "DTSDKName", "DTSDKBuild", "MinimumOSVersion"
            ])
        }

        let jsonCandidates = [
            toolchainDir.appendingPathComponent("ToolchainInfo.json"),
            toolchainDir.appendingPathComponent("manifest.json")
        ]
        for jsonURL in jsonCandidates where fm.fileExists(atPath: jsonURL.path) {
            if let data = try? Data(contentsOf: jsonURL),
               let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if swiftTag == nil {
                    swiftTag = firstNonEmptyString(in: dict, keys: ["swiftTag", "swift_tag", "tag", "version"])
                }
                if sdkVersion == nil {
                    sdkVersion = firstNonEmptyString(in: dict, keys: ["builtWithSDKVersion", "sdkVersion", "sdk_version"])
                }
            }
        }

        return FrameworkMetadata(swiftTag: swiftTag, builtWithSDKVersion: sdkVersion)
    }

    private nonisolated static func firstNonEmptyString(in dict: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let raw = dict[key] as? String {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    nonisolated static func isValidArm64MachO(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let headerData = try? handle.read(upToCount: MemoryLayout<mach_header_64>.size),
              headerData.count >= 4 else {
            return false
        }

        let magic = headerData.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        if magic == MH_MAGIC_64 {
            guard headerData.count >= MemoryLayout<mach_header_64>.size else { return false }
            let cpuType = headerData.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 4, as: cpu_type_t.self)
            }
            return cpuType == CPU_TYPE_ARM64
        }
        if magic == FAT_MAGIC || magic == FAT_CIGAM || magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64 {
            return true
        }
        return false
    }

    private nonisolated static func directoryOrFileByteSize(at url: URL, fileManager fm: FileManager) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }

        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: nil
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let itemURL as URL in enumerator {
            guard let vals = try? itemURL.resourceValues(forKeys: keys),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let size = vals.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }
}
