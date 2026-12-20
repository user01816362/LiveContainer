//
//  LCAgentExtendedAppTools+SettingsCertificatesAndStorage.swift
//  LiveContainerSwiftUI
//
//  Multi-LiveContainer launch priority/IPA export, certificate management,
//  SideStore reset, dyld/bundle export, and App Group maintenance handlers.
//

import Foundation
import Security

extension LCAgentExtendedAppTools {
    @MainActor
    static func settingsMultiLCPriority(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let known = (LCSharedUtils.lcUnorderedUrlSchemes() ?? ["livecontainer", "livecontainer2", "livecontainer3"])
            .map { $0.lowercased() }
        let knownSet = Set(known)
        let installedSet = Set(known.filter { $0 == "livecontainer" || LCUtils.isAppSchemeInstalled($0) })

        if let requestedValues = args["schemes"]?.arrayValue {
            guard DataManager.shared.model.multiLCStatus != 2 else {
                return errorOutcome("Multi-LC launch priority can only be changed from the primary LiveContainer.")
            }
            var ordered: [String] = []
            for item in requestedValues {
                guard let raw = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      !raw.isEmpty else { continue }
                guard knownSet.contains(raw) else {
                    return errorOutcome("Unknown LiveContainer scheme '\(raw)'. Known: \(known.joined(separator: ", ")).")
                }
                if !ordered.contains(raw) {
                    ordered.append(raw)
                }
            }
            guard !ordered.isEmpty else {
                return errorOutcome("schemes array must contain at least one valid scheme.")
            }
            for scheme in known where installedSet.contains(scheme) && !ordered.contains(scheme) {
                ordered.append(scheme)
            }
            LCUtils.appGroupUserDefault.set(ordered, forKey: multiLCLaunchPriorityKey)
            return LCAgentToolExecutionOutcome(content: "Saved multi-LC launch priority: \(ordered.joined(separator: " -> ")).")
        }

        let current = (LCSharedUtils.lcUrlSchemes() ?? known).map { $0.lowercased() }
        let lines = current.map { scheme in
            let installed = installedSet.contains(scheme)
            let inUse = installed ? LCSharedUtils.isLCScheme(inUse: scheme) : false
            return "- \(scheme) (installed=\(installed), in_use=\(inUse))"
        }
        return LCAgentToolExecutionOutcome(content: "Multi-LC launch priority:\n" + lines.joined(separator: "\n"))
    }

    @MainActor
    static func settingsMultiLCBuildIPA(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        guard DataManager.shared.model.multiLCStatus != 2 else {
            return errorOutcome("Secondary LiveContainer IPAs can only be built from the primary LiveContainer.")
        }
        let supportsMultiLCAppGroup = LCUtils.isAppGroupAltStoreLike()
            || (LCUtils.store() == .SelfSigner && LCSharedUtils.appGroupPath() != nil)
        guard supportsMultiLCAppGroup else {
            return errorOutcome("Building a secondary LiveContainer IPA requires an AltStore/SideStore-compatible App Group or Self-Signer with an active App Group.")
        }
        let rawName = trimmedArg(args, "lc_name")
        let lcName = rawName.isEmpty ? "LiveContainer2" : rawName
        guard lcName == "LiveContainer2" || lcName == "LiveContainer3" else {
            return errorOutcome("lc_name must be 'LiveContainer2' or 'LiveContainer3'.")
        }

        let useGameCategory = UserDefaults.standard.bool(forKey: "LCMultiAllowGameCategory")
        let allowGameMode = UserDefaults.standard.bool(forKey: "LCMultiAllowGameMode")
        let openInSideStore = args["open_in_sidestore"]?.boolValue ?? false

        progressHandler?("Building \(lcName) IPA", "Archiving and ad-hoc signing \(lcName)…")
        do {
            let packedURL = try await lcRunOffMain {
                var extraInfo: [String: Any] = [:]
                if useGameCategory {
                    extraInfo["LSApplicationCategoryType"] = "public.app-category.games"
                }
                if allowGameMode {
                    extraInfo["GCSupportsGameMode"] = true
                    extraInfo["LSSupportsGameMode"] = true
                }
                return try LCUtils.archiveIPA(withBundleName: lcName, includingExtraInfoDict: extraInfo)
            }

            let savedURL = try await lcRunOffMain {
                let fm = FileManager.default
                let dir = Self.exportsDirectoryURL()
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let dest = Self.nextAvailableFileURL(in: dir, fileName: "\(lcName).ipa", fileManager: fm)
                try fm.copyItem(at: packedURL, to: dest)
                return dest
            }
            let size = (try? lcCalculateItemSize(at: savedURL)) ?? 0

            if openInSideStore && UserDefaults.sideStoreExist() {
                let bookmark = try packedURL.bookmarkData(
                    options: URL.BookmarkCreationOptions(rawValue: 1 << 11),
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
                LCUtils.openSideStore(delegate: DataManager.shared.model.appModelDelegate, urlStr: packedURL.absoluteString)
                return LCAgentToolExecutionOutcome(
                    content: "Built \(lcName).ipa (\(formatBytes(size))), saved copy to \(savedURL.path), and handed off to built-in SideStore."
                )
            }

            let note = openInSideStore ? " (built-in SideStore not installed; install the exported IPA via your signer)" : ""
            return LCAgentToolExecutionOutcome(
                content: "Built \(lcName).ipa (\(formatBytes(size))) -> \(savedURL.path) (Documents/\(exportsFolderName)/\(savedURL.lastPathComponent))\(note)."
            )
        } catch {
            return errorOutcome("Failed to build \(lcName) IPA: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func settingsImportCertificate(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard model.multiLCStatus != 2 else {
            return errorOutcome("Signing certificates cannot be imported from a secondary LiveContainer.")
        }
        let rawPath = trimmedArg(args, "p12_path")
        guard !rawPath.isEmpty else {
            return errorOutcome("import_certificate requires 'p12_path' (sandbox path to a .p12 file) and 'password'.")
        }
        guard let certificatePassword = args["password"]?.stringValue else {
            return errorOutcome("import_certificate requires a 'password' string argument (use \"\" if the .p12 has an empty password).")
        }

        let resolvedURL: URL
        do {
            resolvedURL = try resolveAllowedSandboxCertificatePath(rawPath, isHiddenUnlocked: model.isHiddenAppUnlocked)
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: "Invalid p12_path: \(error.localizedDescription)"))
        }

        let certificateData: Data
        do {
            certificateData = try await lcRunOffMain {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir), !isDir.boolValue else {
                    throw "Certificate file not found at '\(rawPath)'."
                }
                let attrs = try FileManager.default.attributesOfItem(atPath: resolvedURL.path)
                if let size = (attrs[.size] as? NSNumber)?.uint64Value, size > 4 * 1024 * 1024 {
                    throw "Certificate file exceeds 4 MB safety limit."
                }
                return try Data(contentsOf: resolvedURL)
            }
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: "Failed to read certificate file: \(error.localizedDescription)"))
        }

        guard let certTeamId = LCUtils.getCertTeamId(withKeyData: certificateData, password: certificatePassword),
              let expectedTeamId = LCSharedUtils.teamIdentifier(),
              certTeamId == expectedTeamId else {
            return errorOutcome("Invalid .p12 certificate or password, or certificate Team ID does not match this LiveContainer installation's Team ID.")
        }

        LCSharedUtils.saveCertificateData(certificateData, password: certificatePassword)
        UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")

        return LCAgentToolExecutionOutcome(
            content: "Imported JIT-less signing certificate from '\(resolvedURL.lastPathComponent)' (\(formatBytes(Int64(certificateData.count))), Team ID: \(certTeamId)) and updated LCAppGroupID."
        )
    }

    @MainActor
    static func settingsImportBuiltInSideStoreCert() -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard model.multiLCStatus != 2 else {
            return errorOutcome("Signing certificates cannot be imported from a secondary LiveContainer.")
        }
        guard UserDefaults.sideStoreExist() else {
            return errorOutcome("Built-in SideStore is not installed in this LiveContainer instance.")
        }

        let certQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "signingCertificate",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrService as String: "com.kdt.livecontainer",
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(certQuery as CFDictionary, &item)
        guard status == errSecSuccess else {
            if status == errSecItemNotFound {
                return errorOutcome("No signing certificate was found in built-in SideStore's Keychain.")
            }
            return errorOutcome("Keychain read error while reading built-in SideStore certificate (OSStatus \(status)).")
        }
        guard let certData = item as? Data, !certData.isEmpty else {
            return errorOutcome("Failed to decode built-in SideStore signing certificate data.")
        }

        let passwordQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: "signingCertificatePassword",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecAttrService as String: "com.kdt.livecontainer",
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
        ]
        var passwordItem: CFTypeRef?
        let passwordStatus = SecItemCopyMatching(passwordQuery as CFDictionary, &passwordItem)
        var password = ""
        if passwordStatus == errSecSuccess,
           let passwordData = passwordItem as? Data,
           let pwd = String(data: passwordData, encoding: .utf8) {
            password = pwd
        }

        LCSharedUtils.saveCertificateData(certData, password: password)
        UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")

        let teamId = LCUtils.getCertTeamId(withKeyData: certData, password: password)
        let teamNote = teamId.map { ", Team ID: \($0)" } ?? ""
        return LCAgentToolExecutionOutcome(
            content: "Imported signing certificate from built-in SideStore (\(formatBytes(Int64(certData.count)))\(teamNote))."
        )
    }

    @MainActor
    static func settingsRemoveCertificate(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("remove_certificate removes the stored JIT-less signing certificate and requires confirm: true.")
        }
        guard DataManager.shared.model.multiLCStatus != 2 else {
            return errorOutcome("Signing certificates cannot be removed from a secondary LiveContainer.")
        }
        LCSharedUtils.clearCertificateData()
        UserDefaults.standard.set(nil, forKey: "LCAppGroupID")
        return LCAgentToolExecutionOutcome(
            content: "Removed stored JIT-less signing certificate and cleared LCAppGroupID."
        )
    }

    @MainActor
    static func settingsNukeSideStore(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("nuke_sidestore permanently deletes built-in SideStore's Database and Apps directories and requires confirm: true.")
        }
        guard DataManager.shared.model.multiLCStatus != 2 else {
            return errorOutcome("Built-in SideStore cannot be nuked from a secondary LiveContainer.")
        }
        do {
            let removed = try await lcRunOffMain { () -> [String] in
                let fm = FileManager.default
                let sidestoreAppGroupURL = LCPath.lcGroupDocPath.deletingLastPathComponent()
                let databaseURL = sidestoreAppGroupURL.appendingPathComponent("Database")
                let appsURL = sidestoreAppGroupURL.appendingPathComponent("Apps")
                var deleted: [String] = []
                if fm.fileExists(atPath: databaseURL.path) {
                    try fm.removeItem(at: databaseURL)
                    deleted.append("Database")
                }
                if fm.fileExists(atPath: appsURL.path) {
                    try fm.removeItem(at: appsURL)
                    deleted.append("Apps")
                }
                return deleted
            }
            LCAppStorageSizeStore.shared.invalidateAllData()
            if removed.isEmpty {
                return LCAgentToolExecutionOutcome(content: "No built-in SideStore Database or Apps directories were present to remove.")
            }
            return LCAgentToolExecutionOutcome(
                content: "Removed built-in SideStore directories (\(removed.joined(separator: ", "))) and invalidated storage size cache."
            )
        } catch {
            return errorOutcome("Failed to nuke built-in SideStore: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func settingsExportDyld() async -> LCAgentToolExecutionOutcome {
        do {
            let destURL = try await lcRunOffMain { () -> URL in
                let fm = FileManager.default
                let sourceURL = URL(fileURLWithPath: "/usr/lib/dyld")
                let dir = Self.exportsDirectoryURL()
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let dest = Self.nextAvailableFileURL(in: dir, fileName: sourceURL.lastPathComponent, fileManager: fm)
                try fm.copyItem(at: sourceURL, to: dest)
                return dest
            }
            let size = (try? lcCalculateItemSize(at: destURL)) ?? 0
            return LCAgentToolExecutionOutcome(
                content: "Exported /usr/lib/dyld to \(destURL.path) (Documents/\(exportsFolderName)/\(destURL.lastPathComponent), \(formatBytes(size)))."
            )
        } catch {
            return errorOutcome("Failed to export dyld: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func settingsExportMainBundle(
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        progressHandler?("Exporting Main Bundle", "Copying LiveContainer.app to Documents/\(exportsFolderName)…")
        do {
            let destURL = try await lcRunOffMain { () -> URL in
                let fm = FileManager.default
                let sourceURL = Bundle.main.bundleURL
                let dir = Self.exportsDirectoryURL()
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                let dest = Self.nextAvailableFileURL(in: dir, fileName: sourceURL.lastPathComponent, fileManager: fm)
                try fm.copyItem(at: sourceURL, to: dest)
                return dest
            }
            let size = (try? lcCalculateItemSize(at: destURL)) ?? 0
            return LCAgentToolExecutionOutcome(
                content: "Exported main bundle to \(destURL.path) (Documents/\(exportsFolderName)/\(destURL.lastPathComponent), \(formatBytes(size)))."
            )
        } catch {
            return errorOutcome("Failed to export main bundle: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func settingsMoveAppGroup(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("move_app_group requires confirm: true.")
        }
        guard DataManager.shared.model.multiLCStatus != 2 else {
            return errorOutcome("App Group data folders can only be moved from the primary LiveContainer.")
        }
        let direction = trimmedArg(args, "direction").lowercased()
        let toShared: Bool
        switch direction {
        case "private_to_shared": toShared = true
        case "shared_to_private": toShared = false
        default:
            return errorOutcome("move_app_group requires direction 'private_to_shared' or 'shared_to_private'.")
        }
        do {
            let count = try await lcRunOffMain {
                try LCDataManagementView.performMoveAppGroupFolderSync(toShared: toShared)
            }
            return LCAgentToolExecutionOutcome(
                content: "Moved \(count) App Group item(s) \(toShared ? "from private to shared App Group" : "from shared App Group to private")."
            )
        } catch {
            return errorOutcome("Failed to move App Group folder: \(error.localizedDescription)")
        }
    }

    @MainActor
    static func settingsMoveDanglingFolders(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("move_dangling_folders requires confirm: true.")
        }
        let model = DataManager.shared.model
        guard model.multiLCStatus != 2 else {
            return errorOutcome("Dangling folders can only be moved from the primary LiveContainer.")
        }
        do {
            let moved = try await LCDataManagementView.performMoveDanglingFolders(sharedModel: model)
            return LCAgentToolExecutionOutcome(
                content: "Moved \(moved.dataFolders) dangling data folder(s) and \(moved.moduleFolders) dangling module folder(s) from App Group to private storage."
            )
        } catch {
            return errorOutcome("Failed to move dangling folders: \(error.localizedDescription)")
        }
    }
}
