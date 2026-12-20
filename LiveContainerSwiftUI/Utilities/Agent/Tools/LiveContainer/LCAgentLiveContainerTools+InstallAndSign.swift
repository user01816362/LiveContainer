//
//  LCAgentLiveContainerTools+InstallAndSign.swift
//  LiveContainerSwiftUI
//
//  App installation, uninstallation, and re-signing handlers (`install_ipa`, `uninstall_app`, `resign_app`).
//

import Foundation

extension LCAgentLiveContainerTools {
    // MARK: - 6. install_ipa

    @MainActor
    static func executeInstallIPA(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        guard DataManager.shared.model.multiLCStatus != 2 else {
            return errorOutcome("Cannot install apps from a secondary LiveContainer. Switch to the primary LiveContainer first.")
        }
        let rawPath = trimmedArg(args, "path")
        guard !rawPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path'.")
        }
        let replaceExisting = args["replace_existing"]?.boolValue ?? false
        guard !replaceExisting || args["confirm"]?.boolValue == true else {
            return errorOutcome("Replacing an app requires explicit user approval and confirm=true.")
        }

        let resolvedURL: URL
        switch resolveAllowedLocalArtifactPath(rawPath) {
        case .success(let url):
            resolvedURL = url
        case .failure(let err):
            return err
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
            return errorOutcome("Artifact does not exist at '\(rawPath)'.")
        }

        let fileName = resolvedURL.lastPathComponent
        let ext = resolvedURL.pathExtension.lowercased()

        if isDir.boolValue && ext == "app" {
            let infoPlistURL = resolvedURL.appendingPathComponent("Info.plist")
            guard fm.fileExists(atPath: infoPlistURL.path) else {
                return errorOutcome("Directory '\(fileName)' is missing Info.plist and is not a valid .app bundle.")
            }

            var replacingBundleId: String? = nil
            if replaceExisting,
               let dict = NSDictionary(contentsOf: infoPlistURL) as? [String: Any],
               let bid = dict["CFBundleIdentifier"] as? String,
               !bid.isEmpty {
                replacingBundleId = bid
            }

            progressHandler?("Installing \(fileName)…", "Preparing .app bundle…")
            do {
                let installedApp = try await LCAppInstaller.installCompiledAppBundle(
                    at: resolvedURL,
                    replacingBundleId: replacingBundleId,
                    allowReplaceExisting: replaceExisting,
                    progressHandler: { fraction, status in
                        let pct = Int((min(max(fraction, 0), 1) * 100).rounded())
                        progressHandler?("Installing \(fileName)…", "\(pct)% · \(status)")
                    }
                )
                return LCAgentToolExecutionOutcome(
                    content: """
                    Installed .app bundle successfully:
                    - display_name: \(installedApp.displayName)
                    - bundle_id: \(installedApp.bundleIdentifier)
                    - version: \(installedApp.version)
                    - folder: \(installedApp.appInfo.relativeBundlePath ?? fileName)
                    - replace_existing: \(replaceExisting)
                    """
                )
            } catch {
                return errorOutcome("Failed to install .app bundle '\(fileName)': \(error.localizedDescription)")
            }
        }

        guard !isDir.boolValue && (ext == "ipa" || ext == "tipa") else {
            return errorOutcome("Unsupported artifact '\(fileName)'. Expected a .ipa/.tipa archive or a compiled .app bundle directory.")
        }

        progressHandler?("Installing \(fileName)…", "Starting IPA installation…")
        do {
            let outcome = try await LCAppInstaller.installIPA(
                at: resolvedURL,
                chooseAppToReplace: { options in
                    if replaceExisting {
                        return options.first(where: { $0.isReplace }) ?? options.first
                    } else {
                        return options.first(where: { !$0.isReplace })
                    }
                },
                progressHandler: { fraction, status in
                    let pct = Int((min(max(fraction, 0), 1) * 100).rounded())
                    progressHandler?("Installing \(fileName)…", "\(pct)% · \(status)")
                }
            )

            guard let installedApp = outcome.installedApp else {
                return errorOutcome(outcome.warningMessage ?? "Installation did not complete for '\(fileName)'.")
            }

            var lines: [String] = [
                "Installed IPA successfully:",
                "- display_name: \(installedApp.displayName)",
                "- bundle_id: \(installedApp.bundleIdentifier)",
                "- version: \(installedApp.version)",
                "- folder: \(installedApp.appInfo.relativeBundlePath ?? "")",
                "- replace_existing: \(replaceExisting)"
            ]
            if let warning = outcome.warningMessage, !warning.isEmpty {
                lines.append("- warning: \(warning)")
            }
            return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to install IPA '\(fileName)': \(error.localizedDescription)")
        }
    }

    // MARK: - 7. uninstall_app

    @MainActor
    static func executeUninstallApp(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("Safety guard: uninstall_app is destructive and requires confirm=true. Confirm with the user via ask_user first before uninstalling.")
        }
        guard DataManager.shared.model.multiLCStatus != 2 else {
            return errorOutcome("Cannot uninstall apps from a secondary LiveContainer. Switch to the primary LiveContainer first.")
        }

        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        let deleteData = args["delete_data"]?.boolValue ?? true
        let preserveExternalState = args["preserve_external_state"]?.boolValue ?? false
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide either 'bundle_id' or 'name' to uninstall an app.")
        }

        let model = DataManager.shared.model
        guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
        }
        do {
            try await requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        if app.appInfo is BuiltInSideStoreAppInfo {
            return errorOutcome("Cannot uninstall built-in SideStore.")
        }
        if app.uiIsShared {
            return errorOutcome("Cannot uninstall shared app '\(app.displayName)' directly. Convert it to a private app first in App Settings.")
        }
        if app.isAppRunning || app.isSigningInProgress {
            return errorOutcome("Cannot uninstall '\(app.displayName)' while it is launching or signing.")
        }
        if model.activeDebugApp === app {
            return errorOutcome("Cannot uninstall '\(app.displayName)' while Debug Studio is open for it.")
        }
        let containers = app.uiContainers
        for c in containers {
            if MultitaskManager.isUsing(container: c.folderName) {
                return errorOutcome("Cannot uninstall '\(app.displayName)' while container '\(c.name)' is running in Multitask. Terminate it first with control_running_app.")
            }
            if let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName) {
                return errorOutcome("Cannot uninstall '\(app.displayName)' while container '\(c.name)' is in use by \(runningLC).")
            }
        }

        guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
            return errorOutcome("Cannot locate .app bundle path for '\(app.displayName)'.")
        }

        let displayName = app.displayName
        let resolvedBundleId = app.bundleIdentifier
        let fm = FileManager.default

        do {
            try fm.removeItem(atPath: bundlePath)
        } catch {
            return errorOutcome("Failed to remove app bundle for '\(displayName)': \(error.localizedDescription)")
        }

        model.apps.removeAll { $0 === app }
        model.hiddenApps.removeAll { $0 === app }
        model.arm32EmuApps.removeAll { $0 === app }

        var removedContainers: [String] = []
        var skippedExternal: [String] = []
        var externalStateCleared: [String] = []
        var externalStatePreserved: [String] = []
        var skippedExternalKeychain: [String] = []

        if deleteData {
            for container in containers {
                let dataUUID = container.folderName
                if container.storageBookMark != nil {
                    let label = "\(container.name) [\(dataUUID)]"
                    skippedExternal.append(label)
                    if preserveExternalState {
                        externalStatePreserved.append(label)
                    } else {
                        let resolvedAccess = try? resolveAccessibleContainerURL(container)
                        defer { resolvedAccess?.stopAccess() }
                        if resolvedAccess != nil && container.keychainGroupId == -1 {
                            container.reloadInfoPlist()
                        }
                        let groupId = container.keychainGroupId
                        if resolvedAccess == nil && groupId == -1 {
                            skippedExternalKeychain.append(label)
                        } else {
                            let isUniqueGroup = LCContainer.isKeychainGroupIdUnique(groupId, forFolderName: dataUUID)
                            LCUtils.removeAppKeychain(
                                dataUUID: dataUUID,
                                keychainGroupId: groupId,
                                wipeEntireGroup: isUniqueGroup
                            )
                            externalStateCleared.append(label)
                        }
                        LCSharedUtils.removeWebKitDataStore(forContainerUUID: dataUUID)
                        let tmpSubdir = fm.temporaryDirectory.appendingPathComponent(dataUUID, isDirectory: true)
                        if fm.fileExists(atPath: tmpSubdir.path) {
                            try? fm.removeItem(at: tmpSubdir)
                        }
                    }
                    model.appDataFolderNames.removeAll { $0 == dataUUID }
                } else {
                    let dataURL = LCPath.dataPath.appendingPathComponent(dataUUID)
                    if fm.fileExists(atPath: dataURL.path) {
                        try? fm.removeItem(at: dataURL)
                    }
                    removedContainers.append("\(container.name) [\(dataUUID)]")

                    let isUniqueGroup = LCContainer.isKeychainGroupIdUnique(container.keychainGroupId, forFolderName: dataUUID)
                    LCUtils.removeAppKeychain(
                        dataUUID: dataUUID,
                        keychainGroupId: container.keychainGroupId,
                        wipeEntireGroup: isUniqueGroup
                    )
                    LCSharedUtils.removeWebKitDataStore(forContainerUUID: dataUUID)
                    let tmpSubdir = fm.temporaryDirectory.appendingPathComponent(dataUUID, isDirectory: true)
                    if fm.fileExists(atPath: tmpSubdir.path) {
                        try? fm.removeItem(at: tmpSubdir)
                    }
                    model.appDataFolderNames.removeAll { $0 == dataUUID }
                }
            }
        }

        if model.multiLCStatus != 2 {
            var schemes = Set<String>()
            for remainingApp in model.apps {
                if let appSchemes = remainingApp.appInfo.urlSchemes() as? [String] {
                    schemes.formUnion(appSchemes)
                }
            }
            UserDefaults.lcShared().set(Array(schemes), forKey: "LCGuestURLSchemes")
        }

        LCAppSortManager.shared.refreshSort()
        LCLaunchCatalogSync.syncFromSharedModel()
        AltStoreSourcesViewModel.shared.recomputeAvailableUpdates()

        var lines: [String] = [
            "Uninstalled '\(displayName)' (\(resolvedBundleId)).",
            "- bundle removed: \(bundlePath)",
            "- delete_data: \(deleteData)"
        ]
        if deleteData {
            lines.append("- containers removed (\(removedContainers.count)): \(removedContainers.isEmpty ? "(none)" : removedContainers.joined(separator: ", "))")
            if !skippedExternal.isEmpty {
                lines.append("- external bookmark container files preserved on disk: \(skippedExternal.joined(separator: ", "))")
            }
            if !externalStateCleared.isEmpty {
                lines.append("- external container Keychain/WebKit/tmp cleared (files on disk preserved): \(externalStateCleared.joined(separator: ", "))")
            }
            if !skippedExternalKeychain.isEmpty {
                lines.append("- external container Keychain wipe skipped (bookmark unresolvable, keychainGroupId=-1; WebKit/tmp cleared, files preserved): \(skippedExternalKeychain.joined(separator: ", "))")
            }
            if !externalStatePreserved.isEmpty {
                lines.append("- external container Keychain/WebKit preserved (preserve_external_state=true): \(externalStatePreserved.joined(separator: ", "))")
            }
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }

    // MARK: - 8. resign_app

    @MainActor
    static func executeResignApp(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        let force = args["force"]?.boolValue ?? true
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide either 'bundle_id' or 'name' to re-sign an app.")
        }

        let model = DataManager.shared.model
        guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
        }
        do {
            try await requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        if app.uiIs32bit {
            return errorOutcome("'\(app.displayName)' is a 32-bit app and does not use standard 64-bit JIT-less code signing.")
        }
        if app.uiDontSign {
            return errorOutcome("'\(app.displayName)' has dont_sign enabled. Disable dont_sign via app_update_settings first if you want to sign it.")
        }
        if app.isAppRunning || app.isSigningInProgress {
            return errorOutcome("'\(app.displayName)' is currently launching or already signing.")
        }

        let displayName = app.displayName
        let progressTask: Task<Void, Never>?
        if let progressHandler {
            progressHandler("Re-signing \(displayName)…", "Preparing code signature…")
            progressTask = Task { @MainActor in
                var lastPct = -1
                while !Task.isCancelled {
                    let pct = Int((min(max(app.signProgress, 0), 1) * 100).rounded())
                    if pct != lastPct {
                        lastPct = pct
                        let detail = pct > 0 ? "\(pct)% · Patching & signing binaries…" : "Patching & signing binaries…"
                        progressHandler("Re-signing \(displayName)…", detail)
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        } else {
            progressTask = nil
        }
        defer { progressTask?.cancel() }

        do {
            if force {
                try await app.forceResign()
            } else {
                try await app.signApp(force: false)
            }
            let moduleNote: String
            if let folder = app.appInfo.moduleFolder, !folder.isEmpty {
                moduleNote = " + module folder '\(folder)' & global modules"
            } else if app.appInfo.moduleFolder != nil {
                moduleNote = " + global modules"
            } else {
                moduleNote = " (global modules not re-signed because no module folder is assigned; run module_manage(action: 'sign_folder') if needed)"
            }
            return LCAgentToolExecutionOutcome(
                content: "Successfully re-signed '\(app.displayName)' (\(app.bundleIdentifier), force=\(force))\(moduleNote)."
            )
        } catch {
            var hint = ""
            if !LCSharedUtils.isJITLessConfigured() {
                hint = "\nHint: JIT-less signing certificate is not configured (check livecontainer_diagnostics)."
            }
            return errorOutcome("Failed to re-sign '\(displayName)': \(error.localizedDescription)\(hint)")
        }
    }
}
