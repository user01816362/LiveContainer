//
//  LCAgentBinaryPatchTools+PackageInspect.swift
//  LiveContainerSwiftUI
//
//  IPA/app bundle structural inspection (`package_inspect`) for
//  `LCAgentBinaryPatchTools`.
//

import Foundation

extension LCAgentBinaryPatchTools {
    // MARK: - Tool 5: package_inspect

    private struct ResolvedPackageTarget: Sendable {
        let displayLabel: String
        let sourceKind: String
        let appBundleURL: URL
        let archiveSize: Int64?
        let tempCleanupURL: URL?

        func cleanup() {
            if let tempCleanupURL {
                LCPackageStagingManager.unregisterActiveSession(tempCleanupURL.lastPathComponent)
                try? FileManager.default.removeItem(at: tempCleanupURL)
            }
        }
    }

    private static func resolvePackageInspectTarget(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> ResolvedPackageTarget {
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !sourcePath.isEmpty {
            let resolvedURL = try resolveAllowedLocalPath(sourcePath, preferModules: false)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                throw LCBinaryPatchError.fileNotFound("Source path not found: '\(sourcePath)'.")
            }
            try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)

            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                await emitProgress(progressHandler, stage: "Extracting", detail: "Extracting \(resolvedURL.lastPathComponent) for inspection…")
                return try await lcRunOffMain { () throws -> ResolvedPackageTarget in
                    let fm = FileManager.default
                    let archiveSize = (try? fm.attributesOfItem(atPath: resolvedURL.path)[.size] as? NSNumber)?.int64Value
                    let tempDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)
                    do {
                        if let extractError = LCExtractArchiveAtPath(resolvedURL.path, tempDir.path, .normalizePermissions, nil) {
                            throw LCBinaryPatchError.ioFailed("Failed to extract archive '\(resolvedURL.lastPathComponent)': \(extractError)")
                        }
                        let appURL = try locateAppBundleInExtractedIPA(rootDir: tempDir, fileManager: fm)
                        return ResolvedPackageTarget(
                            displayLabel: "\(resolvedURL.lastPathComponent)/\(appURL.lastPathComponent)",
                            sourceKind: ext.uppercased(),
                            appBundleURL: appURL,
                            archiveSize: archiveSize,
                            tempCleanupURL: tempDir
                        )
                    } catch {
                        LCPackageStagingManager.unregisterActiveSession(tempDir.lastPathComponent)
                        try? fm.removeItem(at: tempDir)
                        throw error
                    }
                }
            }

            if isDir.boolValue && ext == "app" {
                return ResolvedPackageTarget(
                    displayLabel: resolvedURL.lastPathComponent,
                    sourceKind: ".app bundle",
                    appBundleURL: resolvedURL,
                    archiveSize: nil,
                    tempCleanupURL: nil
                )
            }

            throw LCBinaryPatchError.invalidArgument(
                "package_inspect requires an .ipa, .tipa, or .app bundle (got '\(resolvedURL.lastPathComponent)'). For a standalone Mach-O file, use binary_inspect_macho."
            )
        }

        let app = try await lookupInstalledApp(bundleId: bundleId, name: name)
        let bundleURL = URL(fileURLWithPath: app.bundlePath, isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundleURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw LCBinaryPatchError.fileNotFound("App bundle directory does not exist on disk for '\(app.displayName)'.")
        }
        return ResolvedPackageTarget(
            displayLabel: "\(app.displayName) (\(app.bundleId))",
            sourceKind: "Installed App",
            appBundleURL: bundleURL,
            archiveSize: nil,
            tempCleanupURL: nil
        )
    }

    static func executePackageInspect(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        do {
            let target = try await resolvePackageInspectTarget(args: args, progressHandler: progressHandler)
            defer { target.cleanup() }

            await emitProgress(progressHandler, stage: "Inspecting", detail: "Inspecting \(target.displayLabel)…")
            let snapshot = try await LCPackageStagingManager.inspectStagedBundle(
                at: target.appBundleURL,
                mode: .standaloneExport
            )

            let report = try await lcRunOffMain { () throws -> String in
                let fm = FileManager.default
                let bundleURL = target.appBundleURL
                let meta = snapshot.metadata
                let iso = ISO8601DateFormatter()

                var lines: [String] = []
                lines.append("Package Inspection: \(target.displayLabel) [\(target.sourceKind)]")
                lines.append("- Display Name: \(meta.displayName) | Bundle Name: \(meta.bundleName)")
                lines.append("- Bundle ID: \(meta.bundleIdentifier)")
                lines.append("- Version: \(meta.shortVersion) (build \(meta.buildVersion)) | Min iOS: \(meta.minimumOSVersion.isEmpty ? "unspecified" : meta.minimumOSVersion)")
                lines.append("- Main Executable: \(snapshot.executableName) | Architectures: \(snapshot.architectures.isEmpty ? "unknown" : snapshot.architectures.joined(separator: ", "))")
                var sizeLine = "- Bundle Size: \(snapshot.formattedBundleSize) (\(snapshot.bundleSize) bytes)"
                if let archiveSize = target.archiveSize {
                    sizeLine += " | Archive Size: \(ByteCountFormatter.string(fromByteCount: archiveSize, countStyle: .file)) (\(archiveSize) bytes)"
                }
                lines.append(sizeLine)
                lines.append("- Substrate/ElleKit Embedded: \(snapshot.alreadyHasSubstrate)")

                // Info.plist highlights
                let infoURL = bundleURL.appendingPathComponent("Info.plist")
                if let infoData = try? Data(contentsOf: infoURL),
                   let infoDict = try? PropertyListSerialization.propertyList(from: infoData, format: nil) as? [String: Any] {
                    var highlights: [String] = []
                    if let sdk = infoDict["DTSDKName"] as? String, !sdk.isEmpty {
                        highlights.append("sdk=\(sdk)")
                    }
                    if let families = infoDict["UIDeviceFamily"] as? [Int], !families.isEmpty {
                        let names = families.map { $0 == 1 ? "iPhone" : ($0 == 2 ? "iPad" : "\($0)") }
                        highlights.append("deviceFamily=\(names.joined(separator: "/"))")
                    }
                    if let supported = infoDict["UISupportedDevices"] as? [String], !supported.isEmpty {
                        highlights.append("UISupportedDevices=\(supported.count)")
                    }
                    highlights.append("fileSharing=\(meta.hasFileSharingEnabled)")
                    if let urlTypes = infoDict["CFBundleURLTypes"] as? [[String: Any]] {
                        let schemes = Array(Set(urlTypes.flatMap { ($0["CFBundleURLSchemes"] as? [String]) ?? [] }.filter { !$0.isEmpty })).sorted()
                        if !schemes.isEmpty {
                            let preview = schemes.prefix(10).joined(separator: ", ")
                            let more = schemes.count > 10 ? " (+\(schemes.count - 10) more)" : ""
                            highlights.append("urlSchemes=[\(preview)\(more)]")
                        }
                    }
                    if let bgModes = infoDict["UIBackgroundModes"] as? [String], !bgModes.isEmpty {
                        highlights.append("backgroundModes=[\(bgModes.joined(separator: ", "))]")
                    }
                    if let ats = infoDict["NSAppTransportSecurity"] as? [String: Any],
                       (ats["NSAllowsArbitraryLoads"] as? NSNumber)?.boolValue == true {
                        highlights.append("ATS.allowsArbitraryLoads=true")
                    }
                    if let queries = infoDict["LSApplicationQueriesSchemes"] as? [String], !queries.isEmpty {
                        highlights.append("querySchemes=\(queries.count)")
                    }
                    let lprojCount = ((try? fm.contentsOfDirectory(at: bundleURL, includingPropertiesForKeys: nil, options: [])) ?? [])
                        .filter { $0.pathExtension.lowercased() == "lproj" }
                        .count
                    if lprojCount > 0 {
                        highlights.append("localizations=\(lprojCount)")
                    }
                    if !highlights.isEmpty {
                        lines.append("- Info.plist: \(highlights.joined(separator: " | "))")
                    }
                }

                // Main executable Mach-O status (encryption, UUID, signature, rpaths)
                let mainExecURL = snapshot.executableURL ?? LCBoundedFileReader.resolveMachOExecutableURL(for: bundleURL)
                if let execURL = mainExecURL, let parsed = try? LCMachOBinaryEngine.parseMachO(at: execURL) {
                    let encText: String
                    if let enc = parsed.encryptionInfo {
                        encText = enc.cryptid != 0 ? "ENCRYPTED (cryptid=\(enc.cryptid))" : "decrypted (cryptid=0)"
                    } else {
                        encText = "none (unencrypted)"
                    }
                    let sigValid = execURL.path.withCString { checkCodeSignature($0) }
                    let sigText = parsed.codeSignature != nil
                        ? "present (checkCodeSignature=\(sigValid ? "valid" : "invalid/unsigned"))"
                        : "unsigned"
                    let hasModuleLoader = parsed.dylibs.contains { $0.path.contains("ModuleLoader.dylib") || $0.path.contains("TweakLoader.dylib") }
                    let lcPatchedNote = (parsed.fileTypeName == "MH_DYLIB" || hasModuleLoader) ? " | lcPatched=true" : ""
                    lines.append("- Main Mach-O: type=\(parsed.fileTypeName) | uuid=\(parsed.uuid ?? "None") | encryption=\(encText) | signature=\(sigText)\(lcPatchedNote)")
                    if !parsed.rpaths.isEmpty {
                        lines.append("- LC_RPATH: \(parsed.rpaths.joined(separator: ", "))")
                    }
                } else {
                    lines.append("- Main Mach-O: 64-bit header details unavailable (e.g., 32-bit or non-standard Mach-O)")
                }

                // Provisioning profile summary (embedded.mobileprovision)
                var provisionEntitlements: [String: Any]? = nil
                let provURL = bundleURL.appendingPathComponent("embedded.mobileprovision")
                if let provData = try? Data(contentsOf: provURL),
                   let startRange = provData.range(of: Data("<?xml".utf8)) ?? provData.range(of: Data("<plist".utf8)),
                   let endRange = provData.range(of: Data("</plist>".utf8), in: startRange.lowerBound..<provData.endIndex),
                   let provObj = try? PropertyListSerialization.propertyList(
                       from: Data(provData[startRange.lowerBound..<endRange.upperBound]),
                       options: [],
                       format: nil
                   ) as? [String: Any] {
                    var provParts: [String] = []
                    if let pName = provObj["Name"] as? String { provParts.append("name=\(pName)") }
                    if let team = provObj["TeamName"] as? String { provParts.append("team=\(team)") }
                    if let teamIds = provObj["TeamIdentifier"] as? [String], !teamIds.isEmpty {
                        provParts.append("teamId=\(teamIds.joined(separator: ","))")
                    }
                    if let uuid = provObj["UUID"] as? String { provParts.append("uuid=\(uuid)") }
                    if let exp = provObj["ExpirationDate"] as? Date { provParts.append("expires=\(iso.string(from: exp))") }
                    if (provObj["ProvisionsAllDevices"] as? NSNumber)?.boolValue == true {
                        provParts.append("provisionsAllDevices=true")
                    } else if let devices = provObj["ProvisionedDevices"] as? [String] {
                        provParts.append("devices=\(devices.count)")
                    }
                    if let ents = provObj["Entitlements"] as? [String: Any] {
                        provisionEntitlements = ents
                        if let appId = ents["application-identifier"] as? String {
                            provParts.append("appId=\(appId)")
                        }
                        if let taskAllow = ents["get-task-allow"] as? NSNumber {
                            provParts.append("get-task-allow=\(taskAllow.boolValue)")
                        }
                    }
                    lines.append("- Provisioning Profile: \(provParts.isEmpty ? "present" : provParts.joined(separator: " | "))")
                } else {
                    lines.append("- Provisioning Profile: none (no embedded.mobileprovision)")
                }

                // Entitlements summary (embedded Mach-O code signature, fallback note to provisioning profile)
                let execEntXML: String? = mainExecURL.flatMap { url in
                    let xml: String? = getExecutableEntitlementXML(url.path)
                    return (xml?.isEmpty == false) ? xml : nil
                }
                if let execEntXML,
                   let xmlData = execEntXML.data(using: .utf8),
                   let entDict = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any],
                   !entDict.isEmpty {
                    let keys = entDict.keys.sorted()
                    lines.append("")
                    lines.append("Entitlements (\(keys.count) key(s) in main executable):")
                    for key in keys.prefix(25) {
                        lines.append("  - \(key): \(formatPlistSummaryValue(entDict[key]))")
                    }
                    if keys.count > 25 {
                        lines.append("  … (\(keys.count - 25) more entitlement key(s))")
                    }
                } else if let provisionEntitlements, !provisionEntitlements.isEmpty {
                    let keys = provisionEntitlements.keys.sorted()
                    lines.append("")
                    lines.append("Entitlements: none embedded in main executable; provisioning profile template has \(keys.count) key(s):")
                    for key in keys.prefix(20) {
                        lines.append("  - \(key): \(formatPlistSummaryValue(provisionEntitlements[key]))")
                    }
                    if keys.count > 20 {
                        lines.append("  … (\(keys.count - 20) more key(s))")
                    }
                } else {
                    lines.append("- Entitlements: none (unsigned/empty)")
                }

                // Components: PlugIns, Watch, Frameworks, Linked Dylibs
                let plugins = snapshot.components.filter { $0.kind == .appExtension }
                let watchApps = snapshot.components.filter { $0.kind == .watchApp }
                let frameworks = snapshot.components.filter { $0.kind == .framework }
                let linkedDylibs = snapshot.components.filter { $0.kind == .linkedDylib }

                lines.append("")
                lines.append("Components: \(plugins.count) extension(s), \(watchApps.count) Watch app(s), \(frameworks.count) framework/embedded dylib(s), \(linkedDylibs.count) extra non-system dylib(s), \(snapshot.hiddenSystemDylibCount) system dylib(s)")

                if !plugins.isEmpty {
                    lines.append("App Extensions / PlugIns (\(plugins.count)):")
                    for item in plugins.prefix(30) {
                        var extMeta = ""
                        if let rel = item.bundleRelativePath,
                           let extData = try? Data(contentsOf: bundleURL.appendingPathComponent(rel).appendingPathComponent("Info.plist")),
                           let extPlist = try? PropertyListSerialization.propertyList(from: extData, format: nil) as? [String: Any] {
                            let extId = extPlist["CFBundleIdentifier"] as? String
                            let extPt = (extPlist["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String
                            let parts = [extId, extPt].compactMap { $0 }.filter { !$0.isEmpty }
                            if !parts.isEmpty { extMeta = " | \(parts.joined(separator: ", "))" }
                        }
                        let sizeStr = item.formattedSize.isEmpty ? "" : " (\(item.formattedSize))"
                        lines.append("  - \(item.name)\(sizeStr) [\(item.bundleRelativePath ?? item.subtitle)]\(extMeta)")
                    }
                    if plugins.count > 30 {
                        lines.append("  … (\(plugins.count - 30) more extension(s))")
                    }
                }

                if !watchApps.isEmpty {
                    lines.append("Watch Apps (\(watchApps.count)):")
                    for item in watchApps.prefix(15) {
                        let sizeStr = item.formattedSize.isEmpty ? "" : " (\(item.formattedSize))"
                        lines.append("  - \(item.name)\(sizeStr) [\(item.bundleRelativePath ?? item.subtitle)]")
                    }
                }

                if !frameworks.isEmpty {
                    lines.append("Frameworks & Embedded Dylibs (\(frameworks.count)):")
                    for item in frameworks.prefix(40) {
                        let sizeStr = item.formattedSize.isEmpty ? "" : " (\(item.formattedSize))"
                        let weakTag = item.isWeakLinked ? " [weak]" : ""
                        let depTag = item.dependentNames.isEmpty ? "" : " (usedBy: \(item.dependentNames.prefix(3).joined(separator: ", "))\(item.dependentNames.count > 3 ? "…" : ""))"
                        lines.append("  - \(item.name)\(sizeStr)\(weakTag) [\(item.bundleRelativePath ?? item.subtitle)]\(depTag)")
                    }
                    if frameworks.count > 40 {
                        lines.append("  … (\(frameworks.count - 40) more omitted)")
                    }
                }

                if !linkedDylibs.isEmpty {
                    lines.append("Additional Non-System Linked Dylibs (\(linkedDylibs.count)):")
                    for item in linkedDylibs.prefix(30) {
                        let weakTag = item.isWeakLinked ? " [weak]" : ""
                        let sizeStr = item.formattedSize.isEmpty ? "" : " (\(item.formattedSize))"
                        lines.append("  - \(item.name)\(sizeStr)\(weakTag) [\(item.loadCommandPath ?? item.subtitle)]")
                    }
                    if linkedDylibs.count > 30 {
                        lines.append("  … (\(linkedDylibs.count - 30) more omitted)")
                    }
                }

                // Exportable Mach-O binaries summary
                let exportable = (try? lcListExportableBinaries(bundlePath: bundleURL.path)) ?? []
                let allTargets = LCMachOParser.listBundleTargets(bundleURL: bundleURL)
                lines.append("")
                lines.append("Exportable Binaries: \(exportable.count) (total inspectable Mach-O targets: \(allTargets.count))")
                for item in exportable.prefix(40) {
                    lines.append("  - [\(item.kind.rawValue)] \(item.relativePath)")
                }
                if exportable.count > 40 {
                    lines.append("  … (\(exportable.count - 40) more exportable item(s) omitted)")
                }

                return LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n"))
            }

            return LCAgentToolExecutionOutcome(content: truncateOutput(report))
        } catch {
            return LCAgentToolExecutionOutcome(content: error.localizedDescription, isError: true)
        }
    }

    private static func formatPlistSummaryValue(_ value: Any?) -> String {
        guard let value else { return "null" }
        if let str = value as? String {
            return str.count > 120 ? String(str.prefix(120)) + "…" : str
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        if let arr = value as? [Any] {
            let preview = arr.prefix(5).map { formatPlistSummaryValue($0) }.joined(separator: ", ")
            let suffix = arr.count > 5 ? ", … (\(arr.count) total)" : ""
            return "[\(preview)\(suffix)]"
        }
        if let dict = value as? [String: Any] {
            return "{\(dict.count) key(s)}"
        }
        if let data = value as? Data {
            return "<\(data.count) bytes>"
        }
        if let date = value as? Date {
            return ISO8601DateFormatter().string(from: date)
        }
        return String(describing: value)
    }
}
