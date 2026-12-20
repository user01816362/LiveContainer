//
//  LCAgentLiveContainerTools+Containers.swift
//  LiveContainerSwiftUI
//
//  Data container listing and lifecycle management (`app_list_containers`, `app_manage_container`).
//

import Combine
import Foundation

extension LCAgentLiveContainerTools {
    // MARK: - 9. app_list_containers

    private struct ContainerListAppSnap: Sendable {
        struct Entry: Sendable {
            let folderName: String
            let name: String
            let isDefault: Bool
            let isSelected: Bool
            let isShared: Bool
            let isExternal: Bool
            let keychainGroupId: Int
            let inUseMultitask: Bool
            let inUseOtherLC: String?
            let url: URL?
            let accessError: String?
            let stopAccess: @Sendable () -> Void
        }

        let displayName: String
        let bundleId: String
        let entries: [Entry]
    }

    static func executeAppListContainers(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        let includeUnused = args["include_unused"]?.boolValue ?? true
        let hasAppFilter = !bundleId.isEmpty || !name.isEmpty

        let snapshotResult: ToolResolution<([ContainerListAppSnap], Set<String>)> = await MainActor.run {
            let model = DataManager.shared.model
            var allBoundFolders = Set<String>()
            for a in model.apps + model.hiddenApps + model.arm32EmuApps {
                for c in a.uiContainers {
                    allBoundFolders.insert(c.folderName)
                }
            }

            let targetApps: [LCAppModel]
            if hasAppFilter {
                guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                    return .failure(appNotFoundOutcome(model: model, bundleId: bundleId, name: name))
                }
                targetApps = [app]
            } else {
                var seen = Set<ObjectIdentifier>()
                var list: [LCAppModel] = []
                let pool = model.isHiddenAppUnlocked ? (model.apps + model.arm32EmuApps + model.hiddenApps) : (model.apps + model.arm32EmuApps)
                for app in pool where seen.insert(ObjectIdentifier(app)).inserted {
                    list.append(app)
                }
                targetApps = list
            }

            let snaps: [ContainerListAppSnap] = targetApps.map { app in
                let defaultFolder = app.uiDefaultDataFolder ?? app.appInfo.dataUUID
                let selectedFolder = app.uiSelectedContainer?.folderName
                let entries = app.uiContainers.map { c -> ContainerListAppSnap.Entry in
                    let resolvedURL: URL?
                    let accessError: String?
                    let stopAccess: @Sendable () -> Void
                    do {
                        let access = try resolveAccessibleContainerURL(c)
                        resolvedURL = access.url
                        accessError = nil
                        stopAccess = access.stopAccess
                        if c.storageBookMark != nil && c.keychainGroupId == -1 {
                            c.reloadInfoPlist()
                        }
                    } catch {
                        resolvedURL = nil
                        accessError = error.localizedDescription
                        stopAccess = {}
                    }
                    return ContainerListAppSnap.Entry(
                        folderName: c.folderName,
                        name: c.name,
                        isDefault: c.folderName == defaultFolder,
                        isSelected: c.folderName == selectedFolder,
                        isShared: c.isShared,
                        isExternal: c.storageBookMark != nil,
                        keychainGroupId: c.keychainGroupId,
                        inUseMultitask: MultitaskManager.isUsing(container: c.folderName),
                        inUseOtherLC: LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName),
                        url: resolvedURL,
                        accessError: accessError,
                        stopAccess: stopAccess
                    )
                }
                return ContainerListAppSnap(displayName: app.displayName, bundleId: app.bundleIdentifier, entries: entries)
            }
            return .success((snaps, allBoundFolders))
        }

        let appSnaps: [ContainerListAppSnap]
        let allBoundFolders: Set<String>
        switch snapshotResult {
        case .success(let pair):
            appSnaps = pair.0
            allBoundFolders = pair.1
        case .failure(let err):
            return err
        }
        defer {
            for app in appSnaps {
                for entry in app.entries {
                    entry.stopAccess()
                }
            }
        }

        let output: String = await Task.detached(priority: .userInitiated) {
            var lines: [String] = []

            for app in appSnaps {
                lines.append("App: \(app.displayName) (\(app.bundleId)) — \(app.entries.count) container(s)")
                if app.entries.isEmpty {
                    lines.append("  (no containers)")
                } else {
                    for c in app.entries {
                        var tags: [String] = []
                        if c.isDefault { tags.append("DEFAULT") }
                        if c.isSelected { tags.append("SELECTED") }
                        if c.isShared { tags.append("SHARED") }
                        if c.isExternal { tags.append("EXTERNAL") }
                        if c.inUseMultitask { tags.append("RUNNING") }
                        if let lc = c.inUseOtherLC { tags.append("IN_USE(\(lc))") }
                        let tagStr = tags.isEmpty ? "" : " [\(tags.joined(separator: ", "))]"
                        if let err = c.accessError {
                            lines.append("  - \(c.name) | folder=\(c.folderName) | size=unavailable (\(err)) | keychainGroup=\(c.keychainGroupId)\(tagStr)")
                        } else if let url = c.url {
                            let bytes = (try? lcCalculateItemSize(at: url)) ?? 0
                            lines.append("  - \(c.name) | folder=\(c.folderName) | size=\(Self.formatBytes(bytes)) | keychainGroup=\(c.keychainGroupId)\(tagStr)")
                        }
                    }
                }
            }

            if includeUnused {
                let fm = FileManager.default
                let dataRoots = Self.distinctDataContainerRoots()
                var orphans: [(scope: String, name: String, size: Int64, hint: String)] = []
                for (label, _, root) in dataRoots {
                    let entries = (try? fm.contentsOfDirectory(
                        at: root,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    )) ?? []
                    for url in entries {
                        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        guard isDir else { continue }
                        let folderName = url.lastPathComponent
                        guard !allBoundFolders.contains(folderName) else { continue }
                        let bytes = (try? lcCalculateItemSize(at: url)) ?? 0
                        var hint = ""
                        if let plist = NSDictionary(contentsOf: url.appendingPathComponent("LCContainerInfo.plist")) as? [String: Any] {
                            let origApp = plist["appIdentifier"] as? String ?? ""
                            let labelName = plist["name"] as? String ?? ""
                            if !origApp.isEmpty || !labelName.isEmpty {
                                hint = " (formerly: \(labelName.isEmpty ? origApp : "\(labelName) / \(origApp)"))"
                            }
                        }
                        orphans.append((label, folderName, bytes, hint))
                    }
                }
                orphans.sort { $0.size > $1.size }

                lines.append("")
                lines.append("Unused / Orphan Data Folders (\(orphans.count)):")
                if orphans.isEmpty {
                    lines.append("  (none)")
                } else {
                    for o in orphans.prefix(50) {
                        lines.append("  - [\(o.scope)] \(o.name) | size=\(Self.formatBytes(o.size))\(o.hint)")
                    }
                    if orphans.count > 50 {
                        lines.append("  … (\(orphans.count - 50) more orphan folder(s))")
                    }
                }

                // App Group folders
                let appGroupRoots: [(label: String, url: URL)] = {
                    let priv = LCPath.appGroupPath.standardizedFileURL
                    let shared = LCPath.lcGroupAppGroupPath.standardizedFileURL
                    if priv.path == shared.path {
                        return [("Private AppGroup", priv)]
                    }
                    return [("Private AppGroup", priv), ("Shared AppGroup", shared)]
                }()

                var groupLines: [String] = []
                for (label, root) in appGroupRoots {
                    let entries = (try? fm.contentsOfDirectory(
                        at: root,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    )) ?? []
                    for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                        let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        guard isDir else { continue }
                        let bytes = (try? lcCalculateItemSize(at: url)) ?? 0
                        groupLines.append("  - [\(label)] \(url.lastPathComponent) | size=\(Self.formatBytes(bytes))")
                    }
                }
                lines.append("")
                lines.append("App Group Folders (\(groupLines.count)):")
                if groupLines.isEmpty {
                    lines.append("  (none)")
                } else {
                    lines.append(contentsOf: groupLines.prefix(60))
                    if groupLines.count > 60 {
                        lines.append("  … (\(groupLines.count - 60) more App Group folder(s))")
                    }
                }
            }

            return lines.joined(separator: "\n")
        }.value

        return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(output))
    }

    // MARK: - 10. app_manage_container

    private struct OrphanContainerCandidate: Sendable {
        let folderName: String
        let url: URL
        let isShared: Bool
        let size: Int64
        let keychainGroupId: Int
    }

    @MainActor
    static func executeAppManageContainer(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let allowed: Set<String> = ["create", "select", "set_default", "rename", "unbind", "bind_unused", "wipe_keychain", "clear_data", "delete", "cleanup_unused"]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: create, select, set_default, rename, unbind, bind_unused, wipe_keychain, clear_data, delete, cleanup_unused.")
        }

        let confirm = args["confirm"]?.boolValue ?? false
        let model = DataManager.shared.model

        // cleanup_unused does not require a specific app.
        if action == "cleanup_unused" {
            guard confirm else {
                return errorOutcome("Safety guard: 'cleanup_unused' deletes orphan data folders (private & shared), Keychain items, and WebKit stores. Confirm with ask_user first and pass confirm=true.")
            }
            guard model.multiLCStatus != 2 else {
                return errorOutcome("Cannot clean up unused data folders from a secondary LiveContainer.")
            }

            var boundFolders = Set<String>()
            for a in model.apps + model.hiddenApps + model.arm32EmuApps {
                for c in a.uiContainers {
                    boundFolders.insert(c.folderName)
                }
            }
            let boundSnapshot = boundFolders
            let dataRoots = distinctDataContainerRoots()

            let scanResult: (candidates: [OrphanContainerCandidate], skippedInUse: [String])
            do {
                scanResult = try await lcRunOffMain {
                    let fm = FileManager.default
                    var candidates: [OrphanContainerCandidate] = []
                    var skippedInUse: [String] = []
                    for (_, isShared, root) in dataRoots {
                        let entries = (try? fm.contentsOfDirectory(
                            at: root,
                            includingPropertiesForKeys: [.isDirectoryKey],
                            options: [.skipsHiddenFiles]
                        )) ?? []
                        for url in entries {
                            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                            guard isDir else { continue }
                            let folderName = url.lastPathComponent
                            guard !boundSnapshot.contains(folderName) else { continue }
                            if MultitaskManager.isUsing(container: folderName)
                                || LCSharedUtils.getContainerUsingLCScheme(withFolderName: folderName) != nil {
                                skippedInUse.append(folderName)
                                continue
                            }
                            let size = (try? lcCalculateItemSize(at: url)) ?? 0
                            let infoURL = url.appendingPathComponent("LCContainerInfo.plist")
                            var keychainGroupId = -1
                            if let infoDict = NSDictionary(contentsOf: infoURL) as? [String: Any],
                               let groupNum = infoDict["keychainGroupId"] as? NSNumber {
                                keychainGroupId = groupNum.intValue
                            }
                            candidates.append(OrphanContainerCandidate(
                                folderName: folderName,
                                url: url,
                                isShared: isShared,
                                size: size,
                                keychainGroupId: keychainGroupId
                            ))
                        }
                    }
                    return (candidates, skippedInUse)
                }
            } catch {
                return errorOutcome("Failed to scan unused containers: \(error.localizedDescription)")
            }

            let removalPlan: [(candidate: OrphanContainerCandidate, wipeEntireGroup: Bool)] = scanResult.candidates.map { candidate in
                let wipeEntireGroup = candidate.keychainGroupId > 0
                    && LCContainer.isKeychainGroupIdUnique(candidate.keychainGroupId, forFolderName: candidate.folderName)
                return (candidate, wipeEntireGroup)
            }

            let removalOutcome: (removed: [(OrphanContainerCandidate, Bool)], failure: (String, String)?)
            do {
                removalOutcome = try await lcRunOffMain {
                    let fm = FileManager.default
                    var removed: [(OrphanContainerCandidate, Bool)] = []
                    for item in removalPlan {
                        let candidate = item.candidate
                        do {
                            try fm.removeItem(at: candidate.url)
                            let tmpSubdir = fm.temporaryDirectory.appendingPathComponent(candidate.folderName, isDirectory: true)
                            if fm.fileExists(atPath: tmpSubdir.path) {
                                try? fm.removeItem(at: tmpSubdir)
                            }
                            removed.append((candidate, item.wipeEntireGroup))
                        } catch {
                            return (removed, (candidate.folderName, error.localizedDescription))
                        }
                    }
                    return (removed, nil)
                }
            } catch {
                return errorOutcome("Failed while removing unused containers: \(error.localizedDescription)")
            }

            var freedBytes: Int64 = 0
            for (candidate, wipeEntireGroup) in removalOutcome.removed {
                LCUtils.removeAppKeychain(
                    dataUUID: candidate.folderName,
                    keychainGroupId: candidate.keychainGroupId,
                    wipeEntireGroup: wipeEntireGroup
                )
                LCSharedUtils.removeWebKitDataStore(forContainerUUID: candidate.folderName)
                if !candidate.isShared {
                    model.appDataFolderNames.removeAll { $0 == candidate.folderName }
                }
                freedBytes += candidate.size
            }

            if let (failedFolder, reason) = removalOutcome.failure {
                return errorOutcome("Stopped while removing unused container '\(failedFolder)': \(reason) (already deleted \(removalOutcome.removed.count) folder(s), freed \(formatBytes(freedBytes))).")
            }

            let deletedCount = removalOutcome.removed.count
            var msg = deletedCount == 0
                ? "No unused orphan data folders were found to clean up."
                : "Deleted \(deletedCount) unused orphan container folder(s), freed \(formatBytes(freedBytes))."
            if !scanResult.skippedInUse.isEmpty {
                msg += "\nSkipped active/in-use folder(s): \(scanResult.skippedInUse.joined(separator: ", "))"
            }
            return LCAgentToolExecutionOutcome(content: msg)
        }

        // All remaining actions require a specific app.
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide 'bundle_id' or 'name' for container action '\(action)'.")
        }
        guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
        }
        do {
            try await requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        switch action {
        case "create":
            guard model.multiLCStatus != 2 else {
                return errorOutcome("Cannot create containers from a secondary LiveContainer.")
            }
            guard app.uiContainers.count < SharedModel.keychainAccessGroupCount else {
                return errorOutcome("'\(app.displayName)' has reached the maximum container limit (\(SharedModel.keychainAccessGroupCount)).")
            }

            let folderName = UUID().uuidString
            let requestedLabel = trimmedArg(args, "container_name")
            let displayName = requestedLabel.isEmpty ? folderName : requestedLabel
            let baseURL = app.uiIsShared ? LCPath.lcGroupDataPath : LCPath.dataPath
            let destURL = baseURL.appendingPathComponent(folderName, isDirectory: true)

            do {
                try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
            } catch {
                return errorOutcome("Failed to create container directory: \(error.localizedDescription)")
            }

            let newContainer = LCContainer.makeNewContainer(
                folderName: folderName,
                name: displayName,
                isShared: app.uiIsShared
            )
            let keychainGroupId = LCContainer.allocateKeychainGroupId(excluding: app.uiContainers)
            app.uiContainers.append(newContainer)
            if app.uiSelectedContainer == nil {
                app.uiSelectedContainer = newContainer
            }
            if app.uiDefaultDataFolder == nil {
                app.uiDefaultDataFolder = folderName
                app.appInfo.dataUUID = folderName
            }
            app.appInfo.containers = app.uiContainers
            newContainer.makeLCContainerInfoPlist(
                appIdentifier: app.bundleIdentifier,
                keychainGroupId: keychainGroupId
            )
            if !app.uiIsShared && !model.appDataFolderNames.contains(folderName) {
                model.appDataFolderNames.append(folderName)
            }
            LCLaunchCatalogSync.syncFromSharedModel()

            return LCAgentToolExecutionOutcome(
                content: "Created container '\(displayName)' [\(folderName)] for '\(app.displayName)' (keychainGroupId=\(keychainGroupId), shared=\(app.uiIsShared))."
            )

        case "select":
            let query = trimmedArg(args, "container_folder_name")
            guard !query.isEmpty else {
                return errorOutcome("Provide 'container_folder_name' to select a container.")
            }
            guard let target = matchContainer(in: app.uiContainers, query: query) else {
                return containerNotFoundOutcome(app: app, query: query)
            }
            app.uiSelectedContainer = target
            return LCAgentToolExecutionOutcome(
                content: "Selected container '\(target.name)' [\(target.folderName)] for '\(app.displayName)'."
            )

        case "set_default":
            let query = trimmedArg(args, "container_folder_name")
            guard !query.isEmpty else {
                return errorOutcome("Provide 'container_folder_name' to set the default container.")
            }
            guard let target = matchContainer(in: app.uiContainers, query: query) else {
                return containerNotFoundOutcome(app: app, query: query)
            }
            if app.uiSelectedContainer?.folderName == app.uiDefaultDataFolder {
                app.uiSelectedContainer = target
            }
            app.appInfo.dataUUID = target.folderName
            app.uiDefaultDataFolder = target.folderName
            LCLaunchCatalogSync.syncFromSharedModel()
            return LCAgentToolExecutionOutcome(
                content: "Set default container for '\(app.displayName)' to '\(target.name)' [\(target.folderName)]."
            )

        case "rename":
            let query = trimmedArg(args, "container_folder_name")
            let rawNewName = trimmedArg(args, "container_name").isEmpty ? trimmedArg(args, "new_name") : trimmedArg(args, "container_name")
            guard !query.isEmpty else {
                return errorOutcome("Provide 'container_folder_name' to rename a container.")
            }
            guard !rawNewName.isEmpty else {
                return errorOutcome("Provide a non-empty 'container_name' for rename.")
            }
            guard let container = matchContainer(in: app.uiContainers, query: query) else {
                return containerNotFoundOutcome(app: app, query: query)
            }
            if let inUseErr = containerInUseError(app: app, container: container) {
                return errorOutcome(inUseErr)
            }
            let access: (url: URL, stopAccess: @Sendable () -> Void)
            do {
                access = try resolveAccessibleContainerURL(container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            defer { access.stopAccess() }
            if container.storageBookMark != nil && container.keychainGroupId == -1 {
                container.reloadInfoPlist()
            }
            let oldName = container.name
            guard oldName != rawNewName else {
                return LCAgentToolExecutionOutcome(content: "Container [\(container.folderName)] is already named '\(rawNewName)'.")
            }
            container.name = rawNewName
            container.makeLCContainerInfoPlist(
                appIdentifier: app.appInfo.bundleIdentifier() ?? app.bundleIdentifier,
                keychainGroupId: container.keychainGroupId
            )
            app.appInfo.containers = app.uiContainers
            app.objectWillChange.send()
            LCLaunchCatalogSync.syncFromSharedModel()
            return LCAgentToolExecutionOutcome(
                content: "Renamed container [\(container.folderName)] for '\(app.displayName)' from '\(oldName)' to '\(rawNewName)'."
            )

        case "unbind":
            guard model.multiLCStatus != 2 else {
                return errorOutcome("Cannot unbind containers from a secondary LiveContainer.")
            }
            let query = trimmedArg(args, "container_folder_name")
            guard !query.isEmpty else {
                return errorOutcome("Provide 'container_folder_name' to unbind a container.")
            }
            guard let container = matchContainer(in: app.uiContainers, query: query) else {
                return containerNotFoundOutcome(app: app, query: query)
            }
            if let inUseErr = containerInUseError(app: app, container: container) {
                return errorOutcome(inUseErr)
            }
            let label = container.name
            let folderName = container.folderName
            unbindContainerFromApp(container, app: app)
            LCLaunchCatalogSync.syncFromSharedModel()
            return LCAgentToolExecutionOutcome(
                content: "Unbound container '\(label)' [\(folderName)] from '\(app.displayName)'. Files on disk, Keychain, and WebKit data were preserved."
            )

        case "bind_unused":
            guard model.multiLCStatus != 2 else {
                return errorOutcome("Cannot bind unused containers from a secondary LiveContainer.")
            }
            let folderName = trimmedArg(args, "container_folder_name")
            guard !folderName.isEmpty, isSafeSingleComponent(folderName) else {
                return errorOutcome("Provide a valid single-component 'container_folder_name' for bind_unused.")
            }
            guard app.uiContainers.count < SharedModel.keychainAccessGroupCount else {
                return errorOutcome("'\(app.displayName)' has reached the maximum container limit (\(SharedModel.keychainAccessGroupCount)).")
            }
            var boundOwners: [String: String] = [:]
            for a in model.apps + model.hiddenApps + model.arm32EmuApps {
                for c in a.uiContainers {
                    boundOwners[c.folderName] = a.displayName
                }
            }
            if let owner = boundOwners[folderName] {
                return errorOutcome("Container folder '\(folderName)' is already bound to '\(owner)'.")
            }
            let expectedBase = app.uiIsShared ? LCPath.lcGroupDataPath : LCPath.dataPath
            let candidateURL = expectedBase.appendingPathComponent(folderName, isDirectory: true)
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidateURL.path, isDirectory: &isDir), isDir.boolValue else {
                let otherBase = app.uiIsShared ? LCPath.dataPath : LCPath.lcGroupDataPath
                var otherIsDir: ObjCBool = false
                if otherBase.standardizedFileURL.path != expectedBase.standardizedFileURL.path,
                   fm.fileExists(atPath: otherBase.appendingPathComponent(folderName).path, isDirectory: &otherIsDir),
                   otherIsDir.boolValue {
                    let expectedScope = app.uiIsShared ? "shared App Group" : "private"
                    let actualScope = app.uiIsShared ? "private" : "shared App Group"
                    return errorOutcome("Folder '\(folderName)' exists in \(actualScope) storage, but '\(app.displayName)' requires a \(expectedScope) container.")
                }
                return errorOutcome("Unused container folder '\(folderName)' was not found in \(app.uiIsShared ? "shared" : "private") Data/Application.")
            }
            let newContainer = LCContainer(folderName: folderName, name: folderName, isShared: app.uiIsShared)
            newContainer.loadName()
            if newContainer.name == "ERROR" || newContainer.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                newContainer.name = folderName
            }
            if newContainer.keychainGroupId == -1 {
                let freeGroup = LCContainer.allocateKeychainGroupId(excluding: app.uiContainers)
                newContainer.makeLCContainerInfoPlist(appIdentifier: app.bundleIdentifier, keychainGroupId: freeGroup)
            }
            app.uiContainers.append(newContainer)
            if app.uiSelectedContainer == nil {
                app.uiSelectedContainer = newContainer
            }
            if app.uiDefaultDataFolder == nil {
                app.uiDefaultDataFolder = folderName
                app.appInfo.dataUUID = folderName
            }
            app.appInfo.containers = app.uiContainers
            if !app.uiIsShared && !model.appDataFolderNames.contains(folderName) {
                model.appDataFolderNames.append(folderName)
            }
            LCLaunchCatalogSync.syncFromSharedModel()
            return LCAgentToolExecutionOutcome(
                content: "Bound unused container '\(newContainer.name)' [\(folderName)] to '\(app.displayName)' (keychainGroupId=\(newContainer.keychainGroupId), shared=\(app.uiIsShared))."
            )

        case "wipe_keychain":
            guard confirm else {
                return errorOutcome("Safety guard: 'wipe_keychain' permanently deletes Keychain items for the container. Confirm with ask_user first and pass confirm=true.")
            }
            let query = trimmedArg(args, "container_folder_name")
            let target: LCContainer? = query.isEmpty
                ? (app.uiSelectedContainer ?? app.uiContainers.first)
                : matchContainer(in: app.uiContainers, query: query)
            guard let container = target else {
                return containerNotFoundOutcome(app: app, query: query)
            }
            if let inUseErr = containerInUseError(app: app, container: container) {
                return errorOutcome(inUseErr)
            }
            if container.storageBookMark != nil {
                let access: (url: URL, stopAccess: @Sendable () -> Void)
                do {
                    access = try resolveAccessibleContainerURL(container)
                } catch {
                    return errorOutcome(error.localizedDescription)
                }
                defer { access.stopAccess() }
                if container.keychainGroupId == -1 {
                    container.reloadInfoPlist()
                }
            }
            let groupId = container.keychainGroupId
            if container.storageBookMark != nil && groupId == -1 {
                return errorOutcome("Cannot verify keychainGroupId for external container '\(container.name)' [\(container.folderName)]; aborting Keychain wipe.")
            }
            let isUnique = LCContainer.isKeychainGroupIdUnique(groupId, forFolderName: container.folderName)
            LCUtils.removeAppKeychain(
                dataUUID: container.folderName,
                keychainGroupId: groupId,
                wipeEntireGroup: isUnique
            )
            return LCAgentToolExecutionOutcome(
                content: "Wiped Keychain items for container '\(container.name)' [\(container.folderName)] of '\(app.displayName)' (keychainGroupId=\(groupId), wipeEntireGroup=\(isUnique))."
            )

        case "clear_data":
            guard confirm else {
                return errorOutcome("Safety guard: 'clear_data' permanently deletes all files inside the container. Confirm with ask_user first and pass confirm=true.")
            }
            let query = trimmedArg(args, "container_folder_name")
            let target: LCContainer?
            if !query.isEmpty {
                target = matchContainer(in: app.uiContainers, query: query)
            } else {
                target = app.uiSelectedContainer ?? app.uiContainers.first
            }
            guard let container = target else {
                return containerNotFoundOutcome(app: app, query: query)
            }
            if let inUseErr = containerInUseError(app: app, container: container) {
                return errorOutcome(inUseErr)
            }

            let containerAccess: (url: URL, stopAccess: @Sendable () -> Void)
            do {
                containerAccess = try resolveAccessibleContainerURL(container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            defer { containerAccess.stopAccess() }

            if container.storageBookMark != nil && container.keychainGroupId == -1 {
                container.reloadInfoPlist()
            }

            let wipeKeychain = args["wipe_keychain"]?.boolValue ?? false
            let containerURL = containerAccess.url
            let folderName = container.folderName

            do {
                let (removedCount, freedBytes): (Int, Int64) = try await lcRunOffMain {
                    let fm = FileManager.default
                    guard fm.fileExists(atPath: containerURL.path) else { return (0, 0) }
                    let children = try fm.contentsOfDirectory(at: containerURL, includingPropertiesForKeys: nil)
                    var count = 0
                    var bytes: Int64 = 0
                    for item in children {
                        if item.lastPathComponent.lowercased() == "lccontainerinfo.plist" {
                            continue
                        }
                        bytes += (try? lcCalculateItemSize(at: item)) ?? 0
                        try fm.removeItem(at: item)
                        count += 1
                    }
                    let tmpSubdir = fm.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
                    if fm.fileExists(atPath: tmpSubdir.path) {
                        bytes += (try? lcCalculateItemSize(at: tmpSubdir)) ?? 0
                        try? fm.removeItem(at: tmpSubdir)
                    }
                    return (count, bytes)
                }

                LCSharedUtils.removeWebKitDataStore(forContainerUUID: folderName)
                if wipeKeychain {
                    let groupId = container.keychainGroupId
                    let isUnique = LCContainer.isKeychainGroupIdUnique(groupId, forFolderName: folderName)
                    LCUtils.removeAppKeychain(
                        dataUUID: folderName,
                        keychainGroupId: groupId,
                        wipeEntireGroup: isUnique
                    )
                }

                return LCAgentToolExecutionOutcome(
                    content: "Cleared data in container '\(container.name)' [\(folderName)] for '\(app.displayName)': removed \(removedCount) top-level item(s), freed \(formatBytes(freedBytes)), cleared WebKit store\(wipeKeychain ? " and Keychain" : "")."
                )
            } catch {
                return errorOutcome("Failed to clear container data: \(error.localizedDescription)")
            }

        case "delete":
            guard confirm else {
                return errorOutcome("Safety guard: 'delete' permanently deletes the container directory, Keychain items, and WebKit data. Confirm with ask_user first and pass confirm=true.")
            }
            guard model.multiLCStatus != 2 else {
                return errorOutcome("Cannot delete containers from a secondary LiveContainer.")
            }
            let query = trimmedArg(args, "container_folder_name")
            guard !query.isEmpty else {
                return errorOutcome("Provide 'container_folder_name' to delete a specific container.")
            }
            guard let container = matchContainer(in: app.uiContainers, query: query) else {
                return containerNotFoundOutcome(app: app, query: query)
            }
            if container.storageBookMark != nil {
                return errorOutcome("Refusing to delete external bookmark container '\(container.name)' from disk. Manage external folders directly in Container Settings.")
            }
            if let inUseErr = containerInUseError(app: app, container: container) {
                return errorOutcome(inUseErr)
            }

            let folderName = container.folderName
            let containerURL = container.containerURL
            let groupId = container.keychainGroupId
            let isUnique = LCContainer.isKeychainGroupIdUnique(groupId, forFolderName: folderName)

            let freedBytes: Int64
            do {
                freedBytes = try await lcRunOffMain {
                    let fm = FileManager.default
                    let size = (try? lcCalculateItemSize(at: containerURL)) ?? 0
                    if fm.fileExists(atPath: containerURL.path) {
                        try fm.removeItem(at: containerURL)
                    }
                    let tmpSubdir = fm.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
                    if fm.fileExists(atPath: tmpSubdir.path) {
                        try? fm.removeItem(at: tmpSubdir)
                    }
                    return size
                }
            } catch {
                return errorOutcome("Failed to delete container '\(container.name)': \(error.localizedDescription)")
            }

            LCUtils.removeAppKeychain(
                dataUUID: folderName,
                keychainGroupId: groupId,
                wipeEntireGroup: isUnique
            )
            LCSharedUtils.removeWebKitDataStore(forContainerUUID: folderName)

            unbindContainerFromApp(container, app: app)
            model.appDataFolderNames.removeAll { $0 == folderName }
            LCLaunchCatalogSync.syncFromSharedModel()

            return LCAgentToolExecutionOutcome(
                content: "Deleted container '\(container.name)' [\(folderName)] from '\(app.displayName)' (freed \(formatBytes(freedBytes)), wiped Keychain & WebKit store)."
            )

        default:
            return errorOutcome("Unsupported container action '\(action)'.")
        }
    }

    private static func distinctDataContainerRoots() -> [(label: String, isShared: Bool, url: URL)] {
        let priv = LCPath.dataPath.standardizedFileURL
        let shared = LCPath.lcGroupDataPath.standardizedFileURL
        if priv.path == shared.path {
            return [("Private", false, priv)]
        }
        return [("Private", false, priv), ("Shared", true, shared)]
    }

    @MainActor
    private static func unbindContainerFromApp(_ container: LCContainer, app: LCAppModel) {
        let folderName = container.folderName
        app.uiContainers.removeAll { $0 === container }
        if folderName == app.uiDefaultDataFolder && !app.uiContainers.isEmpty {
            let nextDefault = app.uiContainers[0]
            app.appInfo.dataUUID = nextDefault.folderName
            app.uiDefaultDataFolder = nextDefault.folderName
        }
        if app.uiSelectedContainer === container && !app.uiContainers.isEmpty {
            app.uiSelectedContainer = app.uiContainers.first { $0.folderName == app.uiDefaultDataFolder } ?? app.uiContainers.first
        }
        if app.uiContainers.isEmpty {
            app.uiSelectedContainer = nil
            app.uiDefaultDataFolder = nil
            app.appInfo.dataUUID = nil
        }
        app.appInfo.containers = app.uiContainers
    }

    @MainActor
    private static func containerInUseError(app: LCAppModel, container: LCContainer) -> String? {
        if DataManager.shared.model.activeDebugApp === app {
            return "Cannot modify container '\(container.name)' while Debug Studio is open for '\(app.displayName)'."
        }
        if MultitaskManager.isUsing(container: container.folderName) {
            return "Container '\(container.name)' is currently running in Multitask. Terminate the app first via control_running_app."
        }
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            return "Container '\(container.name)' is currently in use by \(usingLC)."
        }
        return nil
    }
}
