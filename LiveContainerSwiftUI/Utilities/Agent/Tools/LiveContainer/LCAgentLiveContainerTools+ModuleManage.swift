//
//  LCAgentLiveContainerTools+ModuleManage.swift
//  LiveContainerSwiftUI
//
//  Module folder & dylib/framework lifecycle management (`module_manage`).
//

import Foundation

extension LCAgentLiveContainerTools {
    // MARK: - 15. module_manage

    @MainActor
    static func executeModuleManage(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let allowed: Set<String> = [
            "create_folder", "assign_to_app", "enable", "disable",
            "sign_folder", "install_local", "delete",
            "inspect", "rename", "move", "copy", "extract_from_app"
        ]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: \(allowed.sorted().joined(separator: ", ")).")
        }

        let folderArg = trimmedArg(args, "folder")
        let nameArg = trimmedArg(args, "name")
        let confirm = args["confirm"]?.boolValue ?? false

        let fm = FileManager.default
        try? fm.createDirectory(at: LCPath.modulePath, withIntermediateDirectories: true)

        switch action {
        case "create_folder":
            let targetName = folderArg.isEmpty ? nameArg : folderArg
            guard !targetName.isEmpty, isSafeSingleComponent(targetName) else {
                return errorOutcome("Provide a valid single-component 'folder' name for create_folder.")
            }
            guard !protectedModuleNames.contains(targetName.lowercased()) else {
                return errorOutcome("Cannot use protected name '\(targetName)'.")
            }
            let dest = LCPath.modulePath.appendingPathComponent(targetName, isDirectory: true)
            if fm.fileExists(atPath: dest.path) {
                return LCAgentToolExecutionOutcome(content: "Module folder '\(targetName)' already exists.")
            }
            do {
                try fm.createDirectory(at: dest, withIntermediateDirectories: false)
                syncModuleFoldersAndNotify()
                return LCAgentToolExecutionOutcome(content: "Created module folder 'Modules/\(targetName)/'.")
            } catch {
                return errorOutcome("Failed to create module folder '\(targetName)': \(error.localizedDescription)")
            }

        case "assign_to_app":
            let bundleId = trimmedArg(args, "bundle_id")
            let appName = trimmedArg(args, "app_name").isEmpty ? nameArg : trimmedArg(args, "app_name")
            guard !bundleId.isEmpty || !appName.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'app_name' for assign_to_app.")
            }
            let model = DataManager.shared.model
            guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: appName) else {
                return appNotFoundOutcome(model: model, bundleId: bundleId, name: appName)
            }
            do {
                try await requireUnlockedIfNeeded(app)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            if app.uiIsShared {
                return errorOutcome("Cannot assign a private module folder to shared app '\(app.displayName)'. Convert to private or manage in App Settings.")
            }

            if folderArg.isEmpty || folderArg.lowercased() == "none" {
                let prev = app.uiModuleFolder ?? "(none)"
                app.uiModuleFolder = nil
                app.appInfo.save()
                syncModuleFoldersAndNotify()
                return LCAgentToolExecutionOutcome(
                    content: "Cleared module folder assignment on '\(app.displayName)' (was: \(prev))."
                )
            }

            guard isSafeSingleComponent(folderArg) else {
                return errorOutcome("Invalid module folder name '\(folderArg)'.")
            }
            let folderURL = LCPath.modulePath.appendingPathComponent(folderArg, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                return errorOutcome("Module folder '\(folderArg)' does not exist under Modules/. Create it first with module_manage(action: 'create_folder').")
            }

            let prev = app.uiModuleFolder ?? "(none)"
            app.uiModuleFolder = folderArg
            app.appInfo.save()
            syncModuleFoldersAndNotify()
            return LCAgentToolExecutionOutcome(
                content: "Assigned module folder '\(folderArg)' to '\(app.displayName)' (\(app.bundleIdentifier)) (was: \(prev))."
            )

        case "enable", "disable":
            let wantEnabled = (action == "enable")
            guard let target = resolveModuleTargetURL(folder: folderArg, name: nameArg) else {
                return errorOutcome("Could not locate module item/folder matching folder='\(folderArg)' name='\(nameArg)'.")
            }
            let baseName = target.displayName
            if protectedModuleNames.contains(baseName.lowercased()) {
                return errorOutcome("Refusing to \(action) protected LiveContainer file '\(baseName)'.")
            }
            if target.isEnabled == wantEnabled {
                return LCAgentToolExecutionOutcome(
                    content: "'\(baseName)' is already \(wantEnabled ? "enabled" : "disabled")."
                )
            }
            let newName = wantEnabled ? baseName : (baseName + disabledSuffix)
            let newURL = target.parentURL.appendingPathComponent(newName)
            if fm.fileExists(atPath: newURL.path) {
                return errorOutcome("Destination '\(newName)' already exists in \(target.parentURL.lastPathComponent)/.")
            }
            do {
                try fm.moveItem(at: target.actualURL, to: newURL)
                syncModuleFoldersAndNotify()
                return LCAgentToolExecutionOutcome(
                    content: "\(wantEnabled ? "Enabled" : "Disabled") '\(baseName)' in '\(target.parentURL.lastPathComponent)/'."
                )
            } catch {
                return errorOutcome("Failed to \(action) '\(baseName)': \(error.localizedDescription)")
            }

        case "sign_folder":
            let targetURL: URL
            let label: String
            if folderArg.isEmpty {
                targetURL = LCPath.modulePath
                label = "Modules/ (global)"
            } else {
                guard isSafeSingleComponent(folderArg) else {
                    return errorOutcome("Invalid module folder name '\(folderArg)'.")
                }
                targetURL = LCPath.modulePath.appendingPathComponent(folderArg, isDirectory: true)
                label = "Modules/\(folderArg)/"
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir), isDir.boolValue else {
                return errorOutcome("Module folder '\(label)' does not exist.")
            }
            guard LCUtils.certificateData() != nil && LCSharedUtils.certificatePassword() != nil else {
                return errorOutcome("Cannot sign modules: JIT-less signing certificate data or password is missing.")
            }

            progressHandler?("Signing modules…", label)
            do {
                try await LCUtils.signModules(moduleFolderUrl: targetURL, force: true) { progress in
                    let pct = Int((min(max(progress.fractionCompleted, 0), 1) * 100).rounded())
                    Task { @MainActor in
                        progressHandler?("Signing modules…", "\(pct)% · \(label)")
                    }
                }
                NotificationCenter.default.post(name: LCModuleInstallService.modulesNotificationName, object: nil)
                return LCAgentToolExecutionOutcome(content: "Signed all eligible .dylib/.framework binaries in '\(label)'.")
            } catch {
                return errorOutcome("Failed to sign modules in '\(label)': \(error.localizedDescription)")
            }

        case "install_local":
            let rawPath = trimmedArg(args, "path")
            guard !rawPath.isEmpty else {
                return errorOutcome("Missing required parameter 'path' for install_local.")
            }
            let sourceURL: URL
            switch resolveAllowedLocalArtifactPath(rawPath) {
            case .success(let url): sourceURL = url
            case .failure(let err): return err
            }
            guard fm.fileExists(atPath: sourceURL.path) else {
                return errorOutcome("Local module artifact does not exist at '\(rawPath)'.")
            }

            let destFolder: URL
            let destLabel: String
            if folderArg.isEmpty {
                destFolder = LCPath.modulePath
                destLabel = "Modules/ (global)"
            } else {
                guard isSafeSingleComponent(folderArg) else {
                    return errorOutcome("Invalid destination module folder '\(folderArg)'.")
                }
                destFolder = LCPath.modulePath.appendingPathComponent(folderArg, isDirectory: true)
                try? fm.createDirectory(at: destFolder, withIntermediateDirectories: true)
                destLabel = "Modules/\(folderArg)/"
            }

            progressHandler?("Installing module…", sourceURL.lastPathComponent)
            do {
                let result = try await LCModuleInstallService.installDownloadedModule(
                    at: sourceURL,
                    resolvedFileName: sourceURL.lastPathComponent,
                    destinationFolder: destFolder,
                    progressHandler: { prog in
                        let pct = Int((min(max(prog.fraction, 0), 1) * 100).rounded())
                        let status = prog.status
                        Task { @MainActor in
                            progressHandler?("Installing module…", "\(pct)% · \(status)")
                        }
                    }
                )
                syncModuleFoldersAndNotify()
                var lines: [String] = [
                    "Installed local module into '\(destLabel)':",
                    "- installed (\(result.installedNames.count)): \(result.installedNames.joined(separator: ", "))"
                ]
                if !result.skippedNames.isEmpty {
                    lines.append("- skipped: \(result.skippedNames.joined(separator: ", "))")
                }
                if !result.warnings.isEmpty {
                    lines.append("- warnings: \(result.warnings.joined(separator: "; "))")
                }
                if let signWarn = result.signingWarning {
                    lines.append("- signing_warning: \(signWarn)")
                }
                return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
            } catch {
                return errorOutcome("Failed to install local module '\(sourceURL.lastPathComponent)': \(error.localizedDescription)")
            }

        case "inspect":
            let rawPath = trimmedArg(args, "path")
            let sourceURL: URL
            let displayLabel: String
            if !rawPath.isEmpty {
                switch resolveAllowedLocalArtifactPath(rawPath) {
                case .success(let url):
                    sourceURL = url
                    displayLabel = url.lastPathComponent
                case .failure(let err):
                    return err
                }
                guard fm.fileExists(atPath: sourceURL.path) else {
                    return errorOutcome("Module artifact does not exist at '\(rawPath)'.")
                }
            } else {
                guard let target = resolveModuleTargetURL(folder: folderArg, name: nameArg) else {
                    return errorOutcome("Provide 'path' or valid 'folder'/'name' for module_manage(action: 'inspect').")
                }
                sourceURL = target.actualURL
                displayLabel = target.displayName
            }

            let strippedName = displayLabel.hasSuffix(disabledSuffix)
                ? String(displayLabel.dropLast(disabledSuffix.count))
                : displayLabel
            let lowerExt = URL(fileURLWithPath: strippedName).pathExtension.lowercased()
            var isDir: ObjCBool = false
            _ = fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir)

            if lowerExt == "dylib" || (isDir.boolValue && lowerExt == "framework") {
                let isFramework = lowerExt == "framework"
                let parentURL = sourceURL.deletingLastPathComponent()
                let summary: String = await Task.detached(priority: .userInitiated) {
                    let siblingNames = Set(((try? FileManager.default.contentsOfDirectory(atPath: parentURL.path)) ?? []).map {
                        $0.hasSuffix(Self.disabledSuffix) ? String($0.dropLast(Self.disabledSuffix.count)) : $0
                    })
                    let report = LCModuleMachOInspector.inspectBinary(at: sourceURL, siblingKeys: siblingNames)
                    let size = (try? lcCalculateItemSize(at: sourceURL)) ?? 0
                    let sig = Self.signatureSummary(for: sourceURL, isFramework: isFramework)
                    var lines: [String] = [
                        "Module Inspection: \(displayLabel)",
                        "- kind: \(isFramework ? "FRAMEWORK" : "DYLIB") | size=\(Self.formatBytes(size)) | signed=\(sig)",
                        "- valid_macho: \(report.isMachOValid) | arm64_ios: \(report.hasArm64iOSSlice) | simulator_or_mac_only: \(report.isSimulatorOrMacOnly)",
                        "- architectures: \(report.architectures.isEmpty ? "(none)" : report.architectures.joined(separator: ", "))",
                        "- platforms: \(report.platforms.isEmpty ? "(unknown)" : report.platforms.joined(separator: ", "))",
                        "- needs_substrate_ellekit: \(report.needsSubstrate)"
                    ]
                    if !report.knownJailbreakDependencies.isEmpty {
                        lines.append("- jailbreak_deps: \(report.knownJailbreakDependencies.joined(separator: ", "))")
                    }
                    if !report.unresolvedDependencies.isEmpty {
                        lines.append("- unresolved_deps (\(report.unresolvedDependencies.count)): \(report.unresolvedDependencies.prefix(20).joined(separator: ", "))")
                    }
                    if !report.warnings.isEmpty {
                        lines.append("- warnings: \(report.warnings.joined(separator: "; "))")
                    }
                    return lines.joined(separator: "\n")
                }.value
                return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(summary))
            }

            do {
                let queued = try await LCModuleDependencyResolver.inspectModuleFile(at: sourceURL, sourceLabel: displayLabel)
                var lines: [String] = [
                    "Module Package Inspection: \(queued.displayName)",
                    "- kind: \(queued.kind.badgeText) | payloads=\(queued.payloadCount) | size=\(formatBytes(queued.fileSize))",
                    "- arm64_ios_valid: \(queued.hasValidArm64Slice) | needs_ellekit: \(queued.needsElleKit)"
                ]
                if !queued.unresolvedDependencies.isEmpty {
                    lines.append("- unresolved_deps (\(queued.unresolvedDependencies.count)): \(queued.unresolvedDependencies.prefix(20).joined(separator: ", "))")
                }
                return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))
            } catch {
                return errorOutcome("Failed to inspect module '\(displayLabel)': \(error.localizedDescription)")
            }

        case "rename":
            guard let target = resolveModuleTargetURL(folder: folderArg, name: nameArg) else {
                return errorOutcome("Could not locate module item/folder matching folder='\(folderArg)' name='\(nameArg)'.")
            }
            let rawNewName = trimmedArg(args, "new_name")
            guard isSafeSingleComponent(rawNewName) else {
                return errorOutcome("Provide a valid single-component 'new_name' for rename.")
            }
            let cleanNewBase = rawNewName.hasSuffix(disabledSuffix)
                ? String(rawNewName.dropLast(disabledSuffix.count))
                : rawNewName
            guard isSafeSingleComponent(cleanNewBase) else {
                return errorOutcome("Invalid 'new_name' '\(rawNewName)'.")
            }
            if protectedModuleNames.contains(target.displayName.lowercased()) || protectedModuleNames.contains(cleanNewBase.lowercased()) {
                return errorOutcome("Refusing to rename protected LiveContainer module file.")
            }
            let newFileName = target.isEnabled ? cleanNewBase : (cleanNewBase + disabledSuffix)
            let newURL = target.parentURL.appendingPathComponent(newFileName)
            guard newURL.standardizedFileURL != target.actualURL.standardizedFileURL else {
                return LCAgentToolExecutionOutcome(content: "'\(target.displayName)' already has that name.")
            }
            guard !fm.fileExists(atPath: newURL.path) else {
                return errorOutcome("Destination '\(newFileName)' already exists in '\(target.parentURL.lastPathComponent)/'.")
            }
            let isTopDir = isTopLevelModuleDirectory(target, fileManager: fm)
            do {
                try fm.moveItem(at: target.actualURL, to: newURL)
                if isTopDir {
                    let model = DataManager.shared.model
                    for app in model.apps + model.hiddenApps where app.uiModuleFolder == target.displayName {
                        app.uiModuleFolder = cleanNewBase
                        app.appInfo.save()
                    }
                }
                syncModuleFoldersAndNotify()
                return LCAgentToolExecutionOutcome(
                    content: "Renamed '\(target.actualURL.lastPathComponent)' -> '\(newFileName)' in '\(target.parentURL.lastPathComponent)/'."
                )
            } catch {
                return errorOutcome("Failed to rename '\(target.displayName)': \(error.localizedDescription)")
            }

        case "move", "copy":
            let isMove = (action == "move")
            guard let target = resolveModuleTargetURL(folder: folderArg, name: nameArg) else {
                return errorOutcome("Could not locate module item/folder matching folder='\(folderArg)' name='\(nameArg)'.")
            }
            if isMove && protectedModuleNames.contains(target.displayName.lowercased()) {
                return errorOutcome("Refusing to move protected LiveContainer file '\(target.displayName)'.")
            }
            let hasExplicitDest = args["destination_folder"] != nil
            let destArg = trimmedArg(args, "destination_folder")
            let destFolderURL: URL
            let destLabel: String
            if !hasExplicitDest && !isMove {
                destFolderURL = target.parentURL
                destLabel = "\(target.parentURL.lastPathComponent)/"
            } else if destArg.isEmpty || destArg.lowercased() == "root" {
                destFolderURL = LCPath.modulePath
                destLabel = "Modules/ (global)"
            } else {
                guard isSafeSingleComponent(destArg) else {
                    return errorOutcome("Invalid 'destination_folder' '\(destArg)'.")
                }
                let candidate = LCPath.modulePath.appendingPathComponent(destArg, isDirectory: true)
                var destIsDir: ObjCBool = false
                guard fm.fileExists(atPath: candidate.path, isDirectory: &destIsDir), destIsDir.boolValue else {
                    return errorOutcome("Destination folder 'Modules/\(destArg)/' does not exist. Create it first with create_folder.")
                }
                destFolderURL = candidate
                destLabel = "Modules/\(destArg)/"
            }

            let srcStd = target.actualURL.standardizedFileURL.path
            let destDirStd = destFolderURL.standardizedFileURL.path
            if srcStd == destDirStd || destDirStd.hasPrefix(srcStd + "/") {
                return errorOutcome("Cannot \(action) '\(target.displayName)' into itself.")
            }

            if isMove {
                if target.parentURL.standardizedFileURL.path == destDirStd {
                    return LCAgentToolExecutionOutcome(content: "'\(target.displayName)' is already in '\(destLabel)'.")
                }
                let destURL = destFolderURL.appendingPathComponent(target.actualURL.lastPathComponent)
                guard !fm.fileExists(atPath: destURL.path) else {
                    return errorOutcome("Destination '\(target.actualURL.lastPathComponent)' already exists in '\(destLabel)'.")
                }
                let wasTopDir = isTopLevelModuleDirectory(target, fileManager: fm)
                do {
                    try fm.moveItem(at: target.actualURL, to: destURL)
                    if wasTopDir && destDirStd != LCPath.modulePath.standardizedFileURL.path {
                        let model = DataManager.shared.model
                        for app in model.apps + model.hiddenApps where app.uiModuleFolder == target.displayName {
                            app.uiModuleFolder = nil
                            app.appInfo.save()
                        }
                    }
                    syncModuleFoldersAndNotify()
                    return LCAgentToolExecutionOutcome(
                        content: "Moved '\(target.actualURL.lastPathComponent)' to '\(destLabel)'."
                    )
                } catch {
                    return errorOutcome("Failed to move '\(target.displayName)': \(error.localizedDescription)")
                }
            } else {
                let proposedURL = destFolderURL.appendingPathComponent(target.actualURL.lastPathComponent)
                let srcURL = target.actualURL
                var srcIsDir: ObjCBool = false
                _ = fm.fileExists(atPath: srcURL.path, isDirectory: &srcIsDir)
                let isDirectory = srcIsDir.boolValue
                do {
                    let finalURL: URL = try await lcRunOffMain {
                        let localFM = FileManager.default
                        let uniqueDest = Self.nextAvailableCopyURL(for: proposedURL, isDirectory: isDirectory)
                        try localFM.copyItem(at: srcURL, to: uniqueDest)
                        return uniqueDest
                    }
                    syncModuleFoldersAndNotify()
                    return LCAgentToolExecutionOutcome(
                        content: "Copied '\(srcURL.lastPathComponent)' -> '\(finalURL.lastPathComponent)' in '\(destLabel)'."
                    )
                } catch {
                    return errorOutcome("Failed to copy '\(target.displayName)': \(error.localizedDescription)")
                }
            }

        case "extract_from_app":
            let bundleId = trimmedArg(args, "bundle_id")
            let appName = trimmedArg(args, "app_name").isEmpty ? nameArg : trimmedArg(args, "app_name")
            guard !bundleId.isEmpty || !appName.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'app_name' for extract_from_app.")
            }
            let model = DataManager.shared.model
            guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: appName) else {
                return appNotFoundOutcome(model: model, bundleId: bundleId, name: appName)
            }
            do {
                try await requireUnlockedIfNeeded(app)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                return errorOutcome("Cannot locate .app bundle path for '\(app.displayName)'.")
            }

            let destArg = trimmedArg(args, "destination_folder").isEmpty ? folderArg : trimmedArg(args, "destination_folder")
            let destFolderURL: URL
            let destLabel: String
            if destArg.isEmpty {
                destFolderURL = LCPath.modulePath
                destLabel = "Modules/ (global)"
            } else {
                guard isSafeSingleComponent(destArg) else {
                    return errorOutcome("Invalid 'destination_folder' '\(destArg)'.")
                }
                destFolderURL = LCPath.modulePath.appendingPathComponent(destArg, isDirectory: true)
                destLabel = "Modules/\(destArg)/"
            }

            let requestedItems: [String] = (args["items"]?.arrayValue ?? [])
                .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let appDisplayName = app.displayName

            progressHandler?("Extracting modules…", appDisplayName)
            do {
                let copiedURLs: [URL] = try await lcRunOffMain {
                    let allExportable = try lcListExportableBinaries(bundlePath: bundlePath).filter {
                        !Self.protectedModuleNames.contains($0.url.lastPathComponent.lowercased())
                    }
                    guard !allExportable.isEmpty else {
                        throw "No extractable .dylib or .framework binaries were found in '\(appDisplayName)'."
                    }
                    let selected: [AppBinaryExportItem]
                    if requestedItems.isEmpty {
                        selected = allExportable
                    } else {
                        var chosen: [AppBinaryExportItem] = []
                        var seenIds = Set<String>()
                        var missing: [String] = []
                        for query in requestedItems {
                            let matches = allExportable.filter { item in
                                item.relativePath.caseInsensitiveCompare(query) == .orderedSame
                                    || item.url.lastPathComponent.caseInsensitiveCompare(query) == .orderedSame
                                    || item.url.deletingPathExtension().lastPathComponent.caseInsensitiveCompare(query) == .orderedSame
                            }
                            if matches.isEmpty {
                                missing.append(query)
                            } else {
                                for m in matches where seenIds.insert(m.id).inserted {
                                    chosen.append(m)
                                }
                            }
                        }
                        if chosen.isEmpty {
                            let sample = allExportable.prefix(25).map(\.relativePath).joined(separator: ", ")
                            throw "None of the requested items (\(missing.joined(separator: ", "))) matched in '\(appDisplayName)'. Available: \(sample)"
                        }
                        selected = chosen
                    }

                    let localFM = FileManager.default
                    try localFM.createDirectory(at: destFolderURL, withIntermediateDirectories: true)
                    var copied: [URL] = []
                    for item in selected {
                        let proposed = destFolderURL.appendingPathComponent(
                            item.url.lastPathComponent,
                            isDirectory: item.kind == .framework
                        )
                        let destURL = Self.nextAvailableCopyURL(for: proposed, isDirectory: item.kind == .framework)
                        try localFM.copyItem(at: item.url, to: destURL)
                        copied.append(destURL)
                    }
                    return copied
                }

                let patchWarnings = try await LCModuleInstallService.patchAndSignCopiedModules(at: copiedURLs, in: destFolderURL)
                syncModuleFoldersAndNotify()
                var lines: [String] = [
                    "Extracted \(copiedURLs.count) item(s) from '\(appDisplayName)' into '\(destLabel)':",
                    "- items: \(copiedURLs.map(\.lastPathComponent).joined(separator: ", "))"
                ]
                if !patchWarnings.isEmpty {
                    lines.append("- warnings: \(patchWarnings.joined(separator: "; "))")
                }
                return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))
            } catch {
                return errorOutcome("Failed to extract modules from '\(appDisplayName)': \(error.localizedDescription)")
            }

        case "delete":
            guard confirm else {
                return errorOutcome("Safety guard: module_manage(action: 'delete') permanently deletes modules/folders. Confirm with ask_user first and pass confirm=true.")
            }
            guard let target = resolveModuleTargetURL(folder: folderArg, name: nameArg) else {
                return errorOutcome("Could not locate module item/folder matching folder='\(folderArg)' name='\(nameArg)'.")
            }
            if protectedModuleNames.contains(target.displayName.lowercased()) {
                return errorOutcome("Refusing to delete protected LiveContainer file '\(target.displayName)'.")
            }
            let isDeletingTopFolder = isTopLevelModuleDirectory(target, fileManager: fm)

            do {
                try fm.removeItem(at: target.actualURL)
                if isDeletingTopFolder {
                    let model = DataManager.shared.model
                    for app in model.apps + model.hiddenApps where app.uiModuleFolder == target.displayName {
                        app.uiModuleFolder = nil
                        app.appInfo.save()
                    }
                }
                syncModuleFoldersAndNotify()
                return LCAgentToolExecutionOutcome(
                    content: "Deleted '\(target.actualURL.lastPathComponent)' from '\(target.parentURL.lastPathComponent)/'."
                )
            } catch {
                return errorOutcome("Failed to delete '\(target.displayName)': \(error.localizedDescription)")
            }

        default:
            return errorOutcome("Unsupported module action '\(action)'.")
        }
    }
}
