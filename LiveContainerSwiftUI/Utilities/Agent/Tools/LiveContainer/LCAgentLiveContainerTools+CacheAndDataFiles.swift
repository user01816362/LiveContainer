//
//  LCAgentLiveContainerTools+CacheAndDataFiles.swift
//  LiveContainerSwiftUI
//
//  Cache cleanup and sandboxed data container file mutation (`app_clear_cache`, `app_write_data_file`, `app_delete_data_file`).
//

import Foundation

extension LCAgentLiveContainerTools {
    private static let protectedContainerFiles: Set<String> = [
        "lccontainerinfo.plist"
    ]
    // MARK: - 11. app_clear_cache

    static func executeAppClearCache(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let scope = trimmedArg(args, "scope").lowercased()
        let resetAutoCleanStats = args["reset_autoclean_stats"]?.boolValue ?? false
        guard ["app", "all_apps", "temp", "host_caches", "icons", "all", "estimate", "deep_clean"].contains(scope) else {
            return errorOutcome("Invalid scope '\(scope)'. Allowed: app, all_apps, temp, host_caches, icons, all, estimate, deep_clean.")
        }

        switch scope {
        case "estimate":
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            let model = await MainActor.run { DataManager.shared.model }
            var lines: [String] = []

            if !bundleId.isEmpty || !name.isEmpty {
                let targetResult: ToolResolution<LCAppModel> = await MainActor.run {
                    guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                        return .failure(appNotFoundOutcome(model: model, bundleId: bundleId, name: name))
                    }
                    return .success(app)
                }
                let targetApp: LCAppModel
                switch targetResult {
                case .success(let resolvedApp): targetApp = resolvedApp
                case .failure(let err): return err
                }
                do {
                    try await requireUnlockedIfNeeded(targetApp)
                } catch {
                    return errorOutcome(error.localizedDescription)
                }
                await MainActor.run {
                    progressHandler?("Estimating cache size…", targetApp.displayName)
                }
                let appBytes = await LCCacheCleaner.estimateReclaimableBytes(for: targetApp)
                let appDisplay = await MainActor.run { "\(targetApp.displayName) (\(targetApp.bundleIdentifier))" }
                lines.append("Reclaimable cache estimate for '\(appDisplay)':")
                lines.append("- app_reclaimable: \(formatBytes(appBytes)) (\(formatMB(appBytes)), \(appBytes) bytes)")
                lines.append("")
            }

            await MainActor.run {
                progressHandler?("Estimating reclaimable caches…", "Global & Deep Clean")
            }
            let globalBytes = await LCCacheCleaner.estimateGlobalReclaimableBytes(sharedModel: model)
            let deep = await LCCacheCleaner.estimateDeepCleanBytes(sharedModel: model)
            lines.append("Global Safe Clean & Deep Clean Estimates (read-only):")
            lines.append("- global_safe_reclaimable: \(formatBytes(globalBytes)) (\(formatMB(globalBytes)), \(globalBytes) bytes)")
            lines.append("- deep_clean.user_managed_assets: \(formatBytes(deep.userManagedAssetsBytes)) (\(deep.userManagedAssetsBytes) bytes)")
            lines.append("- deep_clean.studio_module_cache: \(formatBytes(deep.studioModuleCacheBytes)) (\(deep.studioModuleCacheBytes) bytes)")
            lines.append("- deep_clean.app_icon_caches: \(formatBytes(deep.appIconCachesBytes)) (\(deep.appIconCachesBytes) bytes)")
            lines.append("- deep_clean.unused_containers_and_orphan_temp: \(formatBytes(deep.unusedContainersAndOrphanTempBytes)) (\(deep.unusedContainersCount) unused container(s), \(deep.unusedContainersAndOrphanTempBytes) bytes)")
            lines.append("- deep_clean.webkit_store_count: \(deep.webKitStoreCount) container store(s)")
            return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))

        case "deep_clean":
            let options = LCDeepCleanOptions(
                includeUserManagedAssets: args["include_user_managed_assets"]?.boolValue ?? false,
                includeWebKitSiteData: args["include_webkit_site_data"]?.boolValue ?? false,
                includeStudioModuleCache: args["include_studio_module_cache"]?.boolValue ?? false,
                includeAppIconCaches: args["include_app_icon_caches"]?.boolValue ?? false,
                includeUnusedContainersAndOrphanTemp: args["include_unused_containers_and_orphan_temp"]?.boolValue ?? false
            )
            guard options.hasAnySelection else {
                return errorOutcome("scope='deep_clean' requires at least one option set to true: include_user_managed_assets, include_webkit_site_data, include_studio_module_cache, include_app_icon_caches, or include_unused_containers_and_orphan_temp.")
            }
            if (options.includeWebKitSiteData || options.includeUnusedContainersAndOrphanTemp) && args["confirm"]?.boolValue != true {
                return errorOutcome("Safety guard: deep_clean with include_webkit_site_data or include_unused_containers_and_orphan_temp permanently deletes cookies/site data or unused containers and requires confirm=true.")
            }

            var selectedLabels: [String] = []
            if options.includeUserManagedAssets { selectedLabels.append("user_managed_assets") }
            if options.includeWebKitSiteData { selectedLabels.append("webkit_site_data") }
            if options.includeStudioModuleCache { selectedLabels.append("studio_module_cache") }
            if options.includeAppIconCaches { selectedLabels.append("app_icon_caches") }
            if options.includeUnusedContainersAndOrphanTemp { selectedLabels.append("unused_containers_and_orphan_temp") }

            let model = await MainActor.run { DataManager.shared.model }
            await MainActor.run {
                progressHandler?("Running Deep Clean…", selectedLabels.joined(separator: ", "))
            }
            let summary = await LCCacheCleaner.cleanDeep(options: options, sharedModel: model)
            if resetAutoCleanStats {
                await MainActor.run {
                    let pool = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
                    for app in pool where !(app.appInfo is BuiltInSideStoreAppInfo) {
                        app.appInfo.resetAutoCleanStats()
                    }
                }
            }
            var notes = formatCleanSummaryNotes(summary)
            if resetAutoCleanStats {
                notes.append("auto-clean stats reset")
            }
            let noteSuffix = notes.isEmpty ? "" : " [\(notes.joined(separator: "; "))]"
            return LCAgentToolExecutionOutcome(
                content: "Deep Clean complete (\(selectedLabels.joined(separator: ", "))): removed \(summary.itemsRemoved) item(s), freed \(formatBytes(summary.bytesFreed)) (\(formatMB(summary.bytesFreed)))\(noteSuffix)."
            )

        case "app":
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            guard !bundleId.isEmpty || !name.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'name' when scope='app'.")
            }

            let targetResult: ToolResolution<(app: LCAppModel, displayName: String, isBuiltIn: Bool)> = await MainActor.run {
                let model = DataManager.shared.model
                guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                    return .failure(appNotFoundOutcome(model: model, bundleId: bundleId, name: name))
                }
                return .success((app, app.displayName, app.appInfo is BuiltInSideStoreAppInfo))
            }

            let target: (app: LCAppModel, displayName: String, isBuiltIn: Bool)
            switch targetResult {
            case .success(let value): target = value
            case .failure(let err): return err
            }

            await MainActor.run {
                progressHandler?("Clearing cache…", target.displayName)
            }

            let summary = await LCCacheCleaner.cleanApp(target.app, includeIconCache: false)

            await MainActor.run {
                if !target.isBuiltIn {
                    if resetAutoCleanStats {
                        target.app.appInfo.resetAutoCleanStats()
                    } else if summary.bytesFreed > 0 {
                        target.app.appInfo.recordAutoClean(withBytesSaved: summary.bytesFreed)
                    }
                }
            }

            var notes = formatCleanSummaryNotes(summary)
            if resetAutoCleanStats && !target.isBuiltIn {
                notes.append("auto-clean stats reset")
            }
            let noteSuffix = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
            return LCAgentToolExecutionOutcome(
                content: summary.itemsRemoved > 0 || summary.bytesFreed > 0
                    ? "Cleared \(summary.itemsRemoved) cache/temp item(s) for '\(target.displayName)', freed \(formatBytes(summary.bytesFreed)) (\(formatMB(summary.bytesFreed)))\(noteSuffix)."
                    : "No clearable cache or temp files were found for '\(target.displayName)'\(noteSuffix)."
            )

        case "icons":
            let (model, apps, appCount): (SharedModel, [LCAppModel], Int) = await MainActor.run {
                let model = DataManager.shared.model
                var seen = Set<ObjectIdentifier>()
                var pool = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
                if UserDefaults.sideStoreExist() {
                    pool.append(LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared))
                }
                let unique = pool.filter { seen.insert(ObjectIdentifier($0)).inserted }
                return (model, unique, unique.count)
            }
            await MainActor.run {
                progressHandler?("Clearing icon caches…", "\(appCount) app(s)")
            }
            let summary = await LCCacheCleaner.cleanDeep(
                options: LCDeepCleanOptions(includeAppIconCaches: true),
                sharedModel: model
            )
            if resetAutoCleanStats {
                await MainActor.run {
                    for app in apps where !(app.appInfo is BuiltInSideStoreAppInfo) {
                        app.appInfo.resetAutoCleanStats()
                    }
                }
            }
            var notes = formatCleanSummaryNotes(summary)
            if resetAutoCleanStats {
                notes.append("auto-clean stats reset")
            }
            let noteSuffix = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
            return LCAgentToolExecutionOutcome(
                content: "Cleared icon caches for \(appCount) app(s), removed \(summary.itemsRemoved) item(s), freed \(formatBytes(summary.bytesFreed)) (\(formatMB(summary.bytesFreed)))\(noteSuffix)."
            )

        case "host_caches":
            await MainActor.run {
                progressHandler?("Clearing host caches…", "LiveContainer Library/Caches")
            }
            let summary = await LCCacheCleaner.cleanHostCachesSafe()
            let notes = formatCleanSummaryNotes(summary)
            let noteSuffix = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
            return LCAgentToolExecutionOutcome(
                content: summary.itemsRemoved > 0 || summary.bytesFreed > 0
                    ? "Cleared \(summary.itemsRemoved) host cache item(s), freed \(formatBytes(summary.bytesFreed)) (\(formatMB(summary.bytesFreed)))\(noteSuffix)."
                    : "Host Library/Caches is already clean\(noteSuffix)."
            )

        case "all_apps":
            let appEntries: [(app: LCAppModel, displayName: String, isBuiltIn: Bool)] = await MainActor.run {
                let model = DataManager.shared.model
                var seen = Set<ObjectIdentifier>()
                var pool = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
                if UserDefaults.sideStoreExist() {
                    pool.append(LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared))
                }
                var entries: [(LCAppModel, String, Bool)] = []
                for app in pool where seen.insert(ObjectIdentifier(app)).inserted {
                    entries.append((app, app.displayName, app.appInfo is BuiltInSideStoreAppInfo))
                }
                return entries
            }

            var totalItems = 0
            var totalBytes: Int64 = 0
            var cleanedApps = 0
            var skippedRunning: [String] = []
            var warnings: [String] = []

            for (index, entry) in appEntries.enumerated() {
                await MainActor.run {
                    progressHandler?("Clearing app caches…", "\(index + 1)/\(appEntries.count) · \(entry.displayName)")
                }
                let summary = await LCCacheCleaner.cleanApp(entry.app, includeIconCache: false)
                totalItems += summary.itemsRemoved
                totalBytes += summary.bytesFreed
                if summary.itemsRemoved > 0 || summary.bytesFreed > 0 {
                    cleanedApps += 1
                }
                skippedRunning.append(contentsOf: summary.skippedRunningContainers)
                warnings.append(contentsOf: summary.warnings)

                await MainActor.run {
                    if !entry.isBuiltIn {
                        if resetAutoCleanStats {
                            entry.app.appInfo.resetAutoCleanStats()
                        } else if summary.bytesFreed > 0 {
                            entry.app.appInfo.recordAutoClean(withBytesSaved: summary.bytesFreed)
                        }
                    }
                }
            }

            let combined = LCCleanSummary(
                bytesFreed: totalBytes,
                itemsRemoved: totalItems,
                skippedRunningContainers: skippedRunning,
                warnings: warnings
            )
            var notes = formatCleanSummaryNotes(combined)
            if resetAutoCleanStats {
                notes.append("auto-clean stats reset")
            }
            let extraSuffix = notes.isEmpty ? "" : " [\(notes.joined(separator: "; "))]"

            return LCAgentToolExecutionOutcome(
                content: "Cache cleanup (all_apps) complete across \(appEntries.count) app(s) (\(cleanedApps) had clearable data): removed \(totalItems) item(s), freed \(formatBytes(totalBytes)) (\(formatMB(totalBytes)))\(extraSuffix)."
            )

        case "all":
            let model = await MainActor.run { DataManager.shared.model }
            await MainActor.run {
                progressHandler?("Clearing caches & temp…", "All apps, App Groups, and host caches")
            }
            let summary = await LCCacheCleaner.cleanAllSafe(sharedModel: model)
            if resetAutoCleanStats {
                await MainActor.run {
                    let model = DataManager.shared.model
                    let pool = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
                    for app in pool where !(app.appInfo is BuiltInSideStoreAppInfo) {
                        app.appInfo.resetAutoCleanStats()
                    }
                }
            }
            var notes = formatCleanSummaryNotes(summary)
            if resetAutoCleanStats {
                notes.append("auto-clean stats reset")
            }
            let extraSuffix = notes.isEmpty ? "" : " [\(notes.joined(separator: "; "))]"
            return LCAgentToolExecutionOutcome(
                content: "Cache cleanup (all) complete: removed \(summary.itemsRemoved) item(s), freed \(formatBytes(summary.bytesFreed)) (\(formatMB(summary.bytesFreed)))\(extraSuffix)."
            )

        case "temp":
            let model = await MainActor.run { DataManager.shared.model }
            await MainActor.run {
                progressHandler?("Clearing temporary files…", "LiveContainer tmp/")
            }
            let summary = await LCCacheCleaner.cleanHostTempSafe(sharedModel: model)
            let notes = formatCleanSummaryNotes(summary)
            let noteSuffix = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
            return LCAgentToolExecutionOutcome(
                content: summary.itemsRemoved > 0 || summary.bytesFreed > 0
                    ? "Cleared \(summary.itemsRemoved) temporary item(s), freed \(formatBytes(summary.bytesFreed)) (\(formatMB(summary.bytesFreed)))\(noteSuffix)."
                    : "Temporary directory is already clean (0 items removed)\(noteSuffix)."
            )

        default:
            return errorOutcome("Unsupported cache scope '\(scope)'.")
        }
    }

    private static func formatCleanSummaryNotes(_ summary: LCCleanSummary) -> [String] {
        var notes: [String] = []
        if !summary.skippedRunningContainers.isEmpty {
            notes.append("skipped \(summary.skippedRunningContainers.count) running container(s)")
        }
        if !summary.warnings.isEmpty {
            notes.append("\(summary.warnings.count) warning(s): \(summary.warnings.prefix(2).joined(separator: "; "))")
        }
        return notes
    }

    // MARK: - 12. app_write_data_file

    static func executeAppWriteDataFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let rawAction = trimmedArg(args, "action").lowercased()
        let action = rawAction.isEmpty ? "write" : rawAction
        guard ["write", "mkdir", "rename"].contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: write, mkdir, rename.")
        }

        let relPath = trimmedArg(args, "path")
        guard !relPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path'.")
        }
        if isProtectedContainerRelativePath(relPath) {
            return errorOutcome("Blocked: refusing to modify protected LiveContainer metadata file '\(relPath)'.")
        }

        let content = args["content"]?.stringValue
        let preservePlistFormat = args["preserve_plist_format"]?.boolValue ?? false
        let newName = trimmedArg(args, "new_name").isEmpty ? trimmedArg(args, "destination") : trimmedArg(args, "new_name")

        if action == "write" && content == nil {
            return errorOutcome("Missing required parameter 'content' for action='write'.")
        }
        if action == "rename" {
            guard isSafeSingleComponent(newName) else {
                return errorOutcome("Provide a valid single-component 'new_name' for action='rename'.")
            }
            if protectedContainerFiles.contains(newName.lowercased()) {
                return errorOutcome("Blocked: refusing to rename to protected LiveContainer metadata file '\(newName)'.")
            }
        }

        let resolved: ResolvedDataContainer
        switch await resolveTargetDataContainer(args: args) {
        case .success(let target): resolved = target
        case .failure(let err): return err
        }
        defer { resolved.stopAccess() }

        return await Task.detached(priority: .userInitiated) {
            do {
                let fm = FileManager.default
                switch action {
                case "mkdir":
                    let dirURL = try Self.resolveSafeContainerRelativePath(
                        rootURL: resolved.rootURL,
                        relativePath: relPath,
                        allowEmpty: false
                    )
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: dirURL.path, isDirectory: &isDir) {
                        if isDir.boolValue {
                            return LCAgentToolExecutionOutcome(content: "Directory '\(relPath)' already exists in \(resolved.label) for '\(resolved.appName)'.")
                        }
                        return Self.errorOutcome("A file already exists at '\(relPath)'.")
                    }
                    let parentDir = dirURL.deletingLastPathComponent()
                    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                    let verifiedURL = try Self.resolveSafeContainerRelativePath(
                        rootURL: resolved.rootURL,
                        relativePath: relPath,
                        allowEmpty: false
                    )
                    try LCFileExplorerService.createFolder(
                        named: verifiedURL.lastPathComponent,
                        in: verifiedURL.deletingLastPathComponent(),
                        rootURL: resolved.rootURL,
                        needsSecurityScope: false
                    )
                    return LCAgentToolExecutionOutcome(
                        content: "Created directory '\(relPath)' in \(resolved.label) for '\(resolved.appName)'."
                    )

                case "rename":
                    let sourceURL = try Self.resolveSafeContainerRelativePath(
                        rootURL: resolved.rootURL,
                        relativePath: relPath,
                        allowEmpty: false
                    )
                    guard fm.fileExists(atPath: sourceURL.path) else {
                        return Self.errorOutcome("Path not found in \(resolved.label): '\(relPath)'.")
                    }
                    let parentRel = (relPath as NSString).deletingLastPathComponent
                    let destRel = (parentRel.isEmpty || parentRel == ".") ? newName : "\(parentRel)/\(newName)"
                    if Self.isProtectedContainerRelativePath(destRel) {
                        return Self.errorOutcome("Blocked: destination '\(destRel)' is protected.")
                    }
                    let destURL = try Self.resolveSafeContainerRelativePath(
                        rootURL: resolved.rootURL,
                        relativePath: destRel,
                        allowEmpty: false
                    )
                    if fm.fileExists(atPath: destURL.path) {
                        return Self.errorOutcome("Destination '\(destRel)' already exists in \(resolved.label).")
                    }
                    try LCFileExplorerService.renameItem(
                        at: sourceURL,
                        to: newName,
                        rootURL: resolved.rootURL,
                        needsSecurityScope: false
                    )
                    return LCAgentToolExecutionOutcome(
                        content: "Renamed '\(relPath)' -> '\(destRel)' in \(resolved.label) for '\(resolved.appName)'."
                    )

                default: // "write"
                    guard let content else {
                        return Self.errorOutcome("Missing required parameter 'content'.")
                    }
                    let fileURL = try Self.resolveSafeContainerRelativePath(
                        rootURL: resolved.rootURL,
                        relativePath: relPath,
                        allowEmpty: false
                    )
                    var isDir: ObjCBool = false
                    let existed = fm.fileExists(atPath: fileURL.path, isDirectory: &isDir)
                    if existed && isDir.boolValue {
                        return Self.errorOutcome("Cannot overwrite directory '\(relPath)' as a file.")
                    }

                    let parentDir = fileURL.deletingLastPathComponent()
                    try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

                    // Re-verify canonical containment after parent directory creation.
                    let verifiedURL = try Self.resolveSafeContainerRelativePath(
                        rootURL: resolved.rootURL,
                        relativePath: relPath,
                        allowEmpty: false
                    )

                    let oldText: String
                    var formatNote = ""
                    if preservePlistFormat {
                        var writeFormatRaw = PropertyListSerialization.PropertyListFormat.xml.rawValue
                        if existed {
                            let existingDoc = try LCFileExplorerService.loadPlistDocument(
                                at: verifiedURL,
                                rootURL: resolved.rootURL,
                                needsSecurityScope: false
                            )
                            writeFormatRaw = existingDoc.writeFormatRaw
                            oldText = existingDoc.rawText.utf8.count <= 512 * 1024 ? existingDoc.rawText : ""
                        } else {
                            oldText = ""
                        }
                        try LCFileExplorerService.savePlistXML(
                            content,
                            to: verifiedURL,
                            rootURL: resolved.rootURL,
                            needsSecurityScope: false,
                            writeFormatRaw: writeFormatRaw
                        )
                        let fmtLabel = (PropertyListSerialization.PropertyListFormat(rawValue: writeFormatRaw) == .xml) ? "XML plist" : "binary plist"
                        formatNote = " [\(fmtLabel)]"
                    } else {
                        if existed, let oldData = try? Data(contentsOf: verifiedURL), oldData.count <= 512 * 1024,
                           let decoded = String(data: oldData, encoding: .utf8) {
                            oldText = decoded
                        } else {
                            oldText = ""
                        }
                        try content.write(to: verifiedURL, atomically: true, encoding: .utf8)
                    }

                    let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                        oldText: oldText,
                        newText: content,
                        filePath: relPath
                    )
                    let verb = existed ? "Updated" : "Created"
                    var body = "\(verb) '\(relPath)'\(formatNote) in \(resolved.label) for '\(resolved.appName)' (\(content.utf8.count) bytes, +\(diff.addedLines) / -\(diff.removedLines) lines)."
                    if !diff.diffPreview.isEmpty {
                        body += "\n\n```diff\n\(diff.diffPreview)\n```"
                    }
                    return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(body))
                }
            } catch {
                return Self.errorOutcome(error.localizedDescription)
            }
        }.value
    }

    // MARK: - 13. app_delete_data_file

    static func executeAppDeleteDataFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("Safety guard: app_delete_data_file is destructive and requires confirm=true. Confirm with ask_user first.")
        }
        let relPath = trimmedArg(args, "path")
        guard !relPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path'.")
        }
        if isProtectedContainerRelativePath(relPath) {
            return errorOutcome("Blocked: refusing to delete protected LiveContainer metadata file '\(relPath)'.")
        }

        let resolved: ResolvedDataContainer
        switch await resolveTargetDataContainer(args: args) {
        case .success(let target): resolved = target
        case .failure(let err): return err
        }
        defer { resolved.stopAccess() }

        return await Task.detached(priority: .userInitiated) {
            do {
                let targetURL = try Self.resolveSafeContainerRelativePath(
                    rootURL: resolved.rootURL,
                    relativePath: relPath,
                    allowEmpty: false
                )
                let fm = FileManager.default
                guard fm.fileExists(atPath: targetURL.path) else {
                    return Self.errorOutcome("Path not found in \(resolved.label): '\(relPath)'.")
                }
                let freed = (try? lcCalculateItemSize(at: targetURL)) ?? 0
                try fm.removeItem(at: targetURL)
                return LCAgentToolExecutionOutcome(
                    content: "Deleted '\(relPath)' from \(resolved.label) for '\(resolved.appName)' (freed \(Self.formatBytes(freed)))."
                )
            } catch {
                return Self.errorOutcome(error.localizedDescription)
            }
        }.value
    }

    // MARK: - Private Resolution, Sandbox & Formatting Helpers

    private struct ResolvedDataContainer: Sendable {
        let appName: String
        let bundleId: String
        let folderName: String
        let label: String
        let rootURL: URL
        let stopAccess: @Sendable () -> Void
    }

    @MainActor
    private static func resolveTargetDataContainer(args: [String: LCJSONValue]) async -> ToolResolution<ResolvedDataContainer> {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        let containerQuery = trimmedArg(args, "container_folder_name")
        guard !bundleId.isEmpty || !name.isEmpty else {
            return .failure(errorOutcome("Provide either 'bundle_id' or 'name' to target an app's data container."))
        }

        let model = DataManager.shared.model
        guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            return .failure(appNotFoundOutcome(model: model, bundleId: bundleId, name: name))
        }
        do {
            try await requireUnlockedIfNeeded(app)
        } catch {
            return .failure(errorOutcome(error.localizedDescription))
        }

        let chosen: LCContainer?
        if !containerQuery.isEmpty {
            chosen = matchContainer(in: app.uiContainers, query: containerQuery)
            if chosen == nil {
                return .failure(containerNotFoundOutcome(app: app, query: containerQuery))
            }
        } else {
            chosen = app.uiSelectedContainer ?? app.uiContainers.first
        }

        guard let container = chosen else {
            return .failure(errorOutcome("Installed app '\(app.displayName)' has no data container yet. Create one via app_manage_container(action: 'create') or launch the app once."))
        }

        let access: (url: URL, stopAccess: @Sendable () -> Void)
        do {
            access = try resolveAccessibleContainerURL(container)
        } catch {
            return .failure(errorOutcome(error.localizedDescription))
        }

        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: access.url.path, isDirectory: &isDir)
        guard exists && isDir.boolValue else {
            access.stopAccess()
            return .failure(errorOutcome("Data container '\(container.name)' [\(container.folderName)] does not exist on disk yet."))
        }

        return .success(ResolvedDataContainer(
            appName: app.displayName,
            bundleId: app.bundleIdentifier,
            folderName: container.folderName,
            label: "data container '\(container.name)' [\(container.folderName)]",
            rootURL: access.url,
            stopAccess: access.stopAccess
        ))
    }

    static func resolveSafeContainerRelativePath(
        rootURL: URL,
        relativePath: String,
        allowEmpty: Bool
    ) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw LCStudioProjectStoreError.fileNotFound(relativePath)
        }

        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if allowEmpty && (trimmed.isEmpty || trimmed == ".") {
            return canonicalRootURL
        }
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
        }

        var cursor = canonicalRootURL
        for comp in components {
            cursor.appendPathComponent(comp)
            if let values = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
            if fm.fileExists(atPath: cursor.path) {
                let resolvedStep = cursor.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
                }
            }
        }

        let finalURL = cursor.resolvingSymlinksInPath().standardizedFileURL
        guard finalURL.path.hasPrefix(rootPrefix), finalURL.path != canonicalRootPath else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        return finalURL
    }

    private static func isProtectedContainerRelativePath(_ relativePath: String) -> Bool {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let components = trimmed.split(separator: "/").map { String($0).lowercased() }
        guard let first = components.first, let last = components.last else { return false }
        return protectedContainerFiles.contains(first) || protectedContainerFiles.contains(last)
    }

    private static func clearDirectoryChildrenSafely(at directoryURL: URL, skipNames: Set<String>) -> LCCacheCleanupResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directoryURL.path),
              let children = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil) else {
            return .empty
        }
        var count = 0
        var bytes: Int64 = 0
        for child in children {
            if skipNames.contains(child.lastPathComponent) {
                continue
            }
            let size = (try? lcCalculateItemSize(at: child)) ?? 0
            if (try? fm.removeItem(at: child)) != nil {
                count += 1
                bytes += size
            }
        }
        return LCCacheCleanupResult(removedItemCount: count, removedBytes: bytes)
    }

    private static func formatMB(_ bytes: Int64) -> String {
        String(format: "%.2f MB", Double(max(0, bytes)) / 1_048_576.0)
    }
}
