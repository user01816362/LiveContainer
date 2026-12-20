//
//  LCAgentExtendedAppTools+AppLifecycle.swift
//  LiveContainerSwiftUI
//
//  App metadata/Info.plist editing, cloning, export, storage migration,
//  lock/hide, URL scheme, and launch URL handlers for `app_lifecycle_manage`.
//

import Foundation
import UIKit

extension LCAgentExtendedAppTools {
    // MARK: - 1. app_lifecycle_manage

    @MainActor
    static func executeAppLifecycleManage(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        switch action {
        case "edit_metadata":
            return await lifecycleEditMetadata(args: args, progressHandler: progressHandler)
        case "replace_info_plist":
            return await lifecycleReplaceInfoPlist(args: args, progressHandler: progressHandler)
        case "reset_metadata":
            return await lifecycleResetMetadata(args: args, progressHandler: progressHandler)
        case "clone":
            return await lifecycleClone(args: args, progressHandler: progressHandler)
        case "export_ipa":
            return await lifecycleExportIPA(args: args, progressHandler: progressHandler)
        case "export_data":
            return await lifecycleExportData(args: args, progressHandler: progressHandler)
        case "export_binaries":
            return await lifecycleExportBinaries(args: args, progressHandler: progressHandler)
        case "move_to_app_group":
            return await lifecycleMoveStorage(args: args, toShared: true, progressHandler: progressHandler)
        case "move_to_private":
            return await lifecycleMoveStorage(args: args, toShared: false, progressHandler: progressHandler)
        case "set_locked":
            return await lifecycleSetLocked(args: args)
        case "set_hidden":
            return await lifecycleSetHidden(args: args)
        case "open_url_scheme":
            return await lifecycleOpenURLScheme(args: args)
        case "open_sidestore":
            return await lifecycleOpenSideStore(args: args)
        case "launch_url":
            return await lifecycleLaunchURL(args: args)
        default:
            return errorOutcome("Unknown app_lifecycle_manage action '\(action)'.")
        }
    }

    @MainActor
    private static func lifecycleEditMetadata(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard model.multiLCStatus != 2 else {
            return errorOutcome("App metadata cannot be edited from a secondary LiveContainer.")
        }
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        guard !(app.appInfo is BuiltInSideStoreAppInfo) else {
            return errorOutcome("Built-in SideStore metadata cannot be edited.")
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let hasAnyField = ["display_name", "bundle_name", "new_bundle_id", "short_version", "version", "build_version", "minimum_os_version"]
            .contains { args[$0]?.stringValue != nil }
        guard hasAnyField else {
            return errorOutcome("Provide at least one field to update: display_name, bundle_name, new_bundle_id, short_version/version, build_version, or minimum_os_version.")
        }

        let resign = args["resign"]?.boolValue ?? false
        if resign, let reason = resignUnavailableReason(for: app) {
            return errorOutcome("Cannot re-sign app: \(reason)")
        }

        let info = app.appInfo
        let beforeSummary = "\(app.displayName) | \(app.bundleIdentifier) | v\(info.shortVersion() ?? "?") (\(info.buildVersion() ?? "?"))"
        let displayName = args["display_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (info.displayName() ?? "")
        let bundleName = args["bundle_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (info.bundleName() ?? "")
        let bundleIdentifier = args["new_bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (info.bundleIdentifier() ?? "")
        let shortVersion = (args["short_version"] ?? args["version"])?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (info.shortVersion() ?? "")
        let buildVersion = args["build_version"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (info.buildVersion() ?? "")
        let minimumOSVersion = args["minimum_os_version"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (info.minimumOSVersion() ?? "")
        let updateExtensions = args["update_extensions"]?.boolValue ?? true
        let updateLocalized = args["update_localized_names"]?.boolValue ?? true

        progressHandler?("Updating metadata", "Saving Info.plist for \(app.displayName)…")
        do {
            try await app.applyCustomMetadata(
                displayName: displayName,
                bundleName: bundleName,
                bundleIdentifier: bundleIdentifier,
                shortVersion: shortVersion,
                buildVersion: buildVersion,
                minimumOSVersion: minimumOSVersion,
                updateExtensionBundleIds: updateExtensions,
                updateLocalizedNames: updateLocalized,
                resignAfterSave: resign
            )
            LCLaunchCatalogSync.syncFromSharedModel()
            let afterSummary = "\(app.displayName) | \(app.bundleIdentifier) | v\(info.shortVersion() ?? "?") (\(info.buildVersion() ?? "?"))"
            let message = "Updated metadata\(resign ? " and re-signed" : "").\nBefore: \(beforeSummary)\nAfter:  \(afterSummary)"
            return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: message))
        } catch {
            return errorOutcome("Failed to update metadata: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func lifecycleReplaceInfoPlist(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("replace_info_plist is destructive and requires confirm: true.")
        }
        let model = DataManager.shared.model
        guard model.multiLCStatus != 2 else {
            return errorOutcome("Info.plist cannot be edited from a secondary LiveContainer.")
        }
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        guard !(app.appInfo is BuiltInSideStoreAppInfo) else {
            return errorOutcome("Built-in SideStore Info.plist cannot be edited.")
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let plistPath = trimmedArg(args, "plist_path")
        let plistXML = args["plist_xml"]?.stringValue ?? ""
        let hasPath = !plistPath.isEmpty
        let hasXML = !plistXML.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasPath != hasXML else {
            return errorOutcome("Provide exactly one of 'plist_path' or 'plist_xml'.")
        }

        let resign = args["resign"]?.boolValue ?? false
        if resign, let reason = resignUnavailableReason(for: app) {
            return errorOutcome("Cannot re-sign app: \(reason)")
        }

        let parsedValues: [String: LCPlistValue]
        do {
            if hasPath {
                let targetBundleURL: URL?
                if let bp = app.appInfo.bundlePath(), !bp.isEmpty {
                    targetBundleURL = URL(fileURLWithPath: bp, isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
                } else {
                    targetBundleURL = nil
                }
                let resolvedURL = try resolveAllowedPlistInputPath(
                    plistPath,
                    isHiddenUnlocked: model.isHiddenAppUnlocked,
                    allowedTargetBundleURL: targetBundleURL
                )
                parsedValues = try await lcRunOffMain {
                    let reader = try LCBoundedFileReader(url: resolvedURL)
                    guard reader.fileSize <= Self.maxPlistReadBytes else {
                        throw "Plist file exceeds 4 MB limit."
                    }
                    let data = try reader.readData(offset: 0, count: Int(reader.fileSize))
                    let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                    guard let dict = obj as? [String: Any] else {
                        throw "Top-level Info.plist must be a dictionary (<dict>)."
                    }
                    return LCPlistValue.dictionaryFromFoundation(dict)
                }
            } else {
                let xmlCopy = plistXML
                parsedValues = try await lcRunOffMain {
                    try LCPlistValue.parseXMLString(xmlCopy)
                }
            }
        } catch {
            return errorOutcome("Invalid Info.plist input: \(error.localizedDescription)")
        }

        progressHandler?("Replacing Info.plist", "Applying validated plist to \(app.displayName)…")
        do {
            let foundationDict = LCPlistValue.foundationDictionary(from: parsedValues)
            try await app.replaceInfoPlist(foundationDict, resignAfterSave: resign)
            LCLaunchCatalogSync.syncFromSharedModel()
            let msg = "Replaced Info.plist (\(parsedValues.count) top-level keys)\(resign ? " and re-signed" : "") for '\(app.displayName)' (\(app.bundleIdentifier), v\(app.version)). Original backup preserved: \(app.appInfo.hasOriginalMetadataBackup())."
            return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: msg))
        } catch {
            return errorOutcome("Failed to replace Info.plist: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func lifecycleResetMetadata(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("reset_metadata is destructive and requires confirm: true.")
        }
        let model = DataManager.shared.model
        guard model.multiLCStatus != 2 else {
            return errorOutcome("App metadata cannot be reset from a secondary LiveContainer.")
        }
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        guard !(app.appInfo is BuiltInSideStoreAppInfo) else {
            return errorOutcome("Built-in SideStore metadata cannot be reset.")
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }
        guard app.appInfo.hasOriginalMetadataBackup() else {
            return errorOutcome("No original Info.plist metadata backup exists for '\(app.displayName)'.")
        }

        let resign = args["resign"]?.boolValue ?? false
        if resign, let reason = resignUnavailableReason(for: app) {
            return errorOutcome("Cannot re-sign app: \(reason)")
        }

        progressHandler?("Resetting metadata", "Restoring original Info.plist for \(app.displayName)…")
        do {
            try await app.resetMetadataToOriginal(resignAfterSave: resign)
            LCLaunchCatalogSync.syncFromSharedModel()
            let msg = "Restored original Info.plist\(resign ? " and re-signed" : "") for '\(app.displayName)' (\(app.bundleIdentifier), v\(app.version))."
            return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: msg))
        } catch {
            return errorOutcome("Failed to reset metadata: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func lifecycleClone(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard model.multiLCStatus != 2 else {
            return errorOutcome("Apps cannot be cloned from a secondary LiveContainer.")
        }
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        guard !(app.appInfo is BuiltInSideStoreAppInfo) else {
            return errorOutcome("Built-in SideStore cannot be cloned.")
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        progressHandler?("Cloning app", "Copying and preparing '\(app.displayName)'…")
        do {
            let cloned = try await LCAppBannerViewController.cloneAppModel(from: app)
            model.apps.append(cloned)
            LCLaunchCatalogSync.syncFromSharedModel()
            let folder = cloned.appInfo.relativeBundlePath ?? ""
            let containerNote = cloned.uiDefaultDataFolder.map { ", initial container: \($0)" } ?? ""
            return LCAgentToolExecutionOutcome(
                content: LCAgentKeychain.scrubSecrets(
                    from: "Cloned '\(app.displayName)' -> '\(cloned.displayName)' (\(cloned.bundleIdentifier)), folder: \(folder), shared: \(cloned.uiIsShared)\(containerNote)."
                )
            )
        } catch {
            return errorOutcome("Failed to clone app: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func lifecycleExportIPA(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        guard !(app.appInfo is BuiltInSideStoreAppInfo) else {
            return errorOutcome("Built-in SideStore cannot be exported.")
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let includeData = args["include_data"]?.boolValue ?? false
        var resolvedContainerURL: URL?
        var stopAccess: (() -> Void)?
        if includeData {
            guard let container = resolveContainer(args: args, on: app) else {
                return containerNotFoundOutcome(app: app, query: trimmedArg(args, "container_folder_name"))
            }
            do {
                let (url, release) = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
                resolvedContainerURL = url
                stopAccess = release
            } catch {
                return errorOutcome("Unable to access container '\(container.name)': \(error.localizedDescription)")
            }
        }
        defer { stopAccess?() }

        let exportsDir = exportsDirectoryURL()
        progressHandler?("Exporting IPA", "Packaging '\(app.displayName)'\(includeData ? " with data" : "")…")
        do {
            let exportedURL = try await LCAppBannerViewController.exportIPAArchive(
                for: app,
                containerURL: resolvedContainerURL,
                containerNeedsSecurityScope: false,
                includeData: includeData,
                destinationDirectory: exportsDir
            )
            let size = (try? lcCalculateItemSize(at: exportedURL)) ?? 0
            return LCAgentToolExecutionOutcome(
                content: "Exported IPA to \(exportedURL.path) (Documents/\(exportsFolderName)/\(exportedURL.lastPathComponent), \(formatBytes(size)), include_data=\(includeData))."
            )
        } catch {
            return errorOutcome("Failed to export IPA: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func lifecycleExportData(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }
        guard let container = resolveContainer(args: args, on: app) else {
            return containerNotFoundOutcome(app: app, query: trimmedArg(args, "container_folder_name"))
        }

        let containerURL: URL
        let stopAccess: () -> Void
        do {
            (containerURL, stopAccess) = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
        } catch {
            return errorOutcome("Unable to access container '\(container.name)': \(error.localizedDescription)")
        }
        defer { stopAccess() }

        let exportsDir = exportsDirectoryURL()
        progressHandler?("Exporting container data", "Archiving '\(container.name)'…")
        do {
            let exportedURL = try await LCAppBannerViewController.exportDataArchive(
                appDisplayName: app.displayName,
                containerName: container.name,
                containerURL: containerURL,
                needsSecurityScope: false,
                destinationDirectory: exportsDir
            )
            let size = (try? lcCalculateItemSize(at: exportedURL)) ?? 0
            return LCAgentToolExecutionOutcome(
                content: "Exported container data to \(exportedURL.path) (Documents/\(exportsFolderName)/\(exportedURL.lastPathComponent), \(formatBytes(size)))."
            )
        } catch {
            return errorOutcome("Failed to export container data: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func lifecycleExportBinaries(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        guard !(app.appInfo is BuiltInSideStoreAppInfo) else {
            return errorOutcome("Built-in SideStore binaries cannot be exported.")
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }
        guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
            return errorOutcome("Unable to read app bundle path.")
        }

        do {
            let allItems = try await lcRunOffMain {
                try lcListExportableBinaries(bundlePath: bundlePath)
            }
            guard !allItems.isEmpty else {
                return errorOutcome("No .dylib or .framework binaries were found in '\(app.displayName)'.")
            }

            let requested = (args["binary_paths"]?.arrayValue ?? [])
                .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            let selected: [AppBinaryExportItem]
            if requested.isEmpty {
                selected = allItems
            } else {
                var matched: [AppBinaryExportItem] = []
                var seenIDs = Set<String>()
                var missing: [String] = []
                for query in requested {
                    let hits = allItems.filter {
                        $0.relativePath.caseInsensitiveCompare(query) == .orderedSame ||
                        $0.url.lastPathComponent.caseInsensitiveCompare(query) == .orderedSame
                    }
                    if hits.isEmpty {
                        missing.append(query)
                    } else {
                        for hit in hits where seenIDs.insert(hit.id).inserted {
                            matched.append(hit)
                        }
                    }
                }
                if !missing.isEmpty {
                    let sample = allItems.prefix(40).map(\.relativePath).joined(separator: ", ")
                    return errorOutcome("Binary path(s) not found: \(missing.joined(separator: ", ")). Available: \(sample)")
                }
                selected = matched
            }

            let exportsDir = exportsDirectoryURL()
            progressHandler?("Exporting binaries", "Archiving \(selected.count) item(s) from '\(app.displayName)'…")
            let archiveURL = try await LCAppBannerViewController.exportBinaryArchive(
                for: app,
                selectedItems: selected,
                destinationDirectory: exportsDir
            )
            let size = (try? lcCalculateItemSize(at: archiveURL)) ?? 0
            let preview = selected.prefix(50).map { "- \($0.relativePath) (\($0.kind.rawValue))" }.joined(separator: "\n")
            let extra = selected.count > 50 ? "\n… and \(selected.count - 50) more." : ""
            return LCAgentToolExecutionOutcome(
                content: "Exported \(selected.count) binary item(s) to \(archiveURL.path) (Documents/\(exportsFolderName)/\(archiveURL.lastPathComponent), \(formatBytes(size))):\n\(preview)\(extra)"
            )
        } catch {
            return errorOutcome("Failed to export binaries: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func lifecycleMoveStorage(
        args: [String: LCJSONValue],
        toShared: Bool,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard model.multiLCStatus != 2 else {
            return errorOutcome("Apps cannot be moved between private and App Group storage from a secondary LiveContainer.")
        }
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        guard !(app.appInfo is BuiltInSideStoreAppInfo) else {
            return errorOutcome("Built-in SideStore cannot be moved.")
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        if toShared {
            if app.uiIsShared {
                return LCAgentToolExecutionOutcome(content: "'\(app.displayName)' is already in shared App Group storage.")
            }
            let supportsSharedAppGroup = LCUtils.isAppGroupAltStoreLike()
                || LCUtils.store() == .ADP
                || (LCUtils.store() == .SelfSigner && LCSharedUtils.appGroupPath() != nil)
            guard supportsSharedAppGroup else {
                return errorOutcome("Moving apps to App Group requires AltStore/SideStore App Group support, ADP, or Self-Signer with an active App Group.")
            }
        } else if !app.uiIsShared {
            return LCAgentToolExecutionOutcome(content: "'\(app.displayName)' is already in private storage.")
        }

        if let busy = appBusyError(app: app, in: model) {
            return errorOutcome(busy)
        }

        let movedContainers = app.uiContainers.filter { $0.storageBookMark == nil }.count
        progressHandler?(toShared ? "Moving to App Group" : "Moving to private storage", "Moving '\(app.displayName)'…")
        do {
            if toShared {
                try await LCAppSettingsView.performMoveToAppGroup(model: app, sharedModel: model)
            } else {
                try await LCAppSettingsView.performMoveToPrivateDoc(model: app, sharedModel: model)
            }
            let newPath = app.appInfo.bundlePath() ?? ""
            return LCAgentToolExecutionOutcome(
                content: "Moved '\(app.displayName)' to \(toShared ? "shared App Group" : "private") storage (path: \(newPath), local containers moved: \(movedContainers))."
            )
        } catch {
            return errorOutcome("Failed to move app: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func lifecycleSetLocked(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let enabled = args["enabled"]?.boolValue else {
            return errorOutcome("set_locked requires a boolean 'enabled' argument.")
        }
        let model = DataManager.shared.model
        if let authError = await ensureAuthenticated(in: model) {
            return authError
        }
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        guard !(app.appInfo is BuiltInSideStoreAppInfo) else {
            return errorOutcome("Built-in SideStore cannot be locked.")
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        if app.delegate == nil {
            app.delegate = model.appModelDelegate
        }
        let wasHidden = app.appInfo.isHidden
        if app.appInfo.isLocked == enabled {
            app.uiIsLocked = enabled
            return LCAgentToolExecutionOutcome(content: "'\(app.displayName)' is already \(enabled ? "locked" : "unlocked").")
        }

        await app.setLocked(newLockState: enabled)
        app.uiIsLocked = app.appInfo.isLocked
        app.uiIsHidden = app.appInfo.isHidden
        if app.delegate == nil {
            syncAppVisibilityLists(app: app, in: model)
        }
        LCLaunchCatalogSync.syncFromSharedModel()

        guard app.appInfo.isLocked == enabled else {
            return errorOutcome("Failed to change lock state for '\(app.displayName)' (authentication required or cancelled).")
        }
        let unhidNote = (!enabled && wasHidden && !app.appInfo.isHidden) ? " Also unhid the app." : ""
        return LCAgentToolExecutionOutcome(content: "'\(app.displayName)' is now \(enabled ? "locked" : "unlocked").\(unhidNote)")
    }

    @MainActor
    private static func lifecycleSetHidden(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard let enabled = args["enabled"]?.boolValue else {
            return errorOutcome("set_hidden requires a boolean 'enabled' argument.")
        }
        let model = DataManager.shared.model
        if let authError = await ensureAuthenticated(in: model) {
            return authError
        }
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        guard !(app.appInfo is BuiltInSideStoreAppInfo) else {
            return errorOutcome("Built-in SideStore cannot be hidden.")
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        if app.delegate == nil {
            app.delegate = model.appModelDelegate
        }
        if app.appInfo.isHidden == enabled {
            app.uiIsHidden = enabled
            return LCAgentToolExecutionOutcome(content: "'\(app.displayName)' is already \(enabled ? "hidden" : "visible").")
        }

        var autoLocked = false
        if enabled && !app.appInfo.isLocked {
            await app.setLocked(newLockState: true)
            app.uiIsLocked = app.appInfo.isLocked
            autoLocked = app.appInfo.isLocked
        }
        await app.toggleHidden()
        app.uiIsHidden = app.appInfo.isHidden
        if app.delegate == nil {
            syncAppVisibilityLists(app: app, in: model)
        }
        LCLaunchCatalogSync.syncFromSharedModel()

        let lockNote = autoLocked ? " (also locked automatically, as required for hidden apps)" : ""
        return LCAgentToolExecutionOutcome(content: "'\(app.displayName)' is now \(enabled ? "hidden" : "visible")\(lockNote).")
    }

    @MainActor
    private static func lifecycleOpenURLScheme(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let raw = trimmedArg(args, "url")
        guard !raw.isEmpty, let url = URL(string: raw), let rawScheme = url.scheme else {
            return errorOutcome("Provide a valid 'url' including a URL scheme (e.g. 'sidestore://').")
        }
        let scheme = rawScheme.lowercased()
        guard isValidURLScheme(scheme), !blockedSchemeNames.contains(scheme) else {
            return errorOutcome("URL scheme '\(scheme)' is invalid or blocked.")
        }
        let hostLower = url.host?.lowercased() ?? ""
        if hostLower == "certificate" {
            return errorOutcome("Certificate callback URLs cannot be opened by the agent.")
        }

        let hasAppTarget = !trimmedArg(args, "bundle_id").isEmpty || !trimmedArg(args, "name").isEmpty
        if hasAppTarget {
            let model = DataManager.shared.model
            guard let app = resolveAppOrError(args: args, in: model) else {
                return appNotFoundOutcome(model: model, args: args)
            }
            do {
                try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
                let containerQuery = trimmedArg(args, "container_folder_name")
                let containerFolder: String?
                if !containerQuery.isEmpty {
                    guard let matched = matchContainer(in: app.uiContainers, query: containerQuery) else {
                        return containerNotFoundOutcome(app: app, query: containerQuery)
                    }
                    containerFolder = matched.folderName
                } else {
                    containerFolder = nil
                }
                try await app.runApp(
                    multitask: true,
                    containerFolderName: containerFolder,
                    urlStr: url.absoluteString
                )
                return LCAgentToolExecutionOutcome(content: "Dispatched '\(url.absoluteString)' to '\(app.displayName)'.")
            } catch {
                return errorOutcome("Failed to open URL in '\(app.displayName)': \(error.localizedDescription)")
            }
        }

        let opened = await UIApplication.shared.open(url)
        if opened {
            return LCAgentToolExecutionOutcome(content: "Opened URL: \(url.absoluteString)")
        }
        return errorOutcome("iOS could not open URL '\(url.absoluteString)' (no handler installed or scheme disallowed).")
    }

    @MainActor
    private static func lifecycleOpenSideStore(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let rawURL = trimmedArg(args, "url")
        if !rawURL.isEmpty {
            guard let parsed = URL(string: rawURL), parsed.scheme?.lowercased() == "sidestore" else {
                return errorOutcome("Optional 'url' for open_sidestore must use the 'sidestore://' scheme.")
            }
            if parsed.host?.lowercased() == "certificate" {
                return errorOutcome("SideStore certificate callback URLs cannot be triggered by the agent.")
            }
        }

        if UserDefaults.sideStoreExist() {
            LCUtils.openSideStore(delegate: DataManager.shared.model.appModelDelegate, urlStr: rawURL.isEmpty ? nil : rawURL)
            return LCAgentToolExecutionOutcome(content: "Triggered launch of built-in SideStore.")
        }

        let target = rawURL.isEmpty ? "sidestore://" : rawURL
        guard let url = URL(string: target) else {
            return errorOutcome("Invalid SideStore URL '\(target)'.")
        }
        let opened = await UIApplication.shared.open(url)
        if opened {
            return LCAgentToolExecutionOutcome(content: "Opened external SideStore (\(url.absoluteString)).")
        }
        let storeHint = LCUtils.store() == .AltStore ? " (active store is AltStore)" : ""
        return errorOutcome("SideStore could not be opened — not installed or unavailable\(storeHint).")
    }

    @MainActor
    private static func lifecycleLaunchURL(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }
        guard let relativeBundlePath = app.appInfo.relativeBundlePath, !relativeBundlePath.isEmpty else {
            return errorOutcome("App '\(app.displayName)' has no relative bundle path.")
        }

        let allowedSchemes = (LCSharedUtils.lcUnorderedUrlSchemes() ?? ["livecontainer", "livecontainer2", "livecontainer3"])
            .map { $0.lowercased() }
        let requestedScheme = trimmedArg(args, "lc_scheme").lowercased()
        let scheme = requestedScheme.isEmpty ? "livecontainer" : requestedScheme
        guard allowedSchemes.contains(scheme) else {
            return errorOutcome("Invalid lc_scheme '\(scheme)'. Allowed: \(allowedSchemes.joined(separator: ", ")).")
        }

        let containerQuery = trimmedArg(args, "container_folder_name")
        let containerFolder: String?
        if !containerQuery.isEmpty {
            guard let matched = matchContainer(in: app.uiContainers, query: containerQuery) else {
                return containerNotFoundOutcome(app: app, query: containerQuery)
            }
            containerFolder = matched.folderName
        } else {
            containerFolder = app.uiSelectedContainer?.folderName
        }

        var components = URLComponents()
        components.scheme = scheme
        components.host = "livecontainer-launch"
        var queryItems = [URLQueryItem(name: "bundle-name", value: relativeBundlePath)]
        if let containerFolder, !containerFolder.isEmpty {
            queryItems.append(URLQueryItem(name: "container-folder-name", value: containerFolder))
        }
        if let forceJIT = args["force_jit"]?.boolValue {
            queryItems.append(URLQueryItem(name: "jit", value: forceJIT ? "true" : "false"))
        }
        let handoffURL = trimmedArg(args, "url")
        if !handoffURL.isEmpty {
            queryItems.append(URLQueryItem(name: "open-url", value: Data(handoffURL.utf8).base64EncodedString()))
        }
        components.queryItems = queryItems

        guard let builtURL = components.url else {
            return errorOutcome("Failed to build launch URL.")
        }
        if args["open"]?.boolValue == true {
            let opened = await UIApplication.shared.open(builtURL)
            if !opened {
                return errorOutcome("Built URL '\(builtURL.absoluteString)', but iOS failed to open it.")
            }
            return LCAgentToolExecutionOutcome(content: "Opened launch URL: \(builtURL.absoluteString)")
        }
        return LCAgentToolExecutionOutcome(content: builtURL.absoluteString)
    }
}
