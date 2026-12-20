//
//  LCAgentExtendedAppTools.swift
//  LiveContainerSwiftUI
//
//  Extended LiveContainer expert tools for the on-device AI Agent:
//  - app_lifecycle_manage: metadata/Info.plist, clone, export, storage move, lock/hide, URL schemes & launch URLs
//  - container_profile_manage: container privacy/spoof profile, leak audit/autofix, telemetry, catalog & presets
//  - app_query_sqlite: strictly read-only SQLite table/row/query inspection
//  - livecontainer_settings: allowlisted global/multitask/JIT/dev settings, sort order, multi-LC & maintenance
//

import AVFoundation
import Combine
import Darwin
import Foundation
import Metal
import Security
import SQLite3
import UIKit
import UserNotifications

enum LCAgentExtendedAppTools {
    private static let exportsFolderName = "Exports"
    private static let multiLCLaunchPriorityKey = "LCMultiLaunchPriority"
    private static let maxPlistReadBytes: UInt64 = 4 * 1024 * 1024
    private static let maxSQLiteRows = 200
    private static let defaultSQLiteRows = 50
    private static let maxSQLiteCellChars = 1024
    private static let maxSQLiteBlobHexBytes = 64
    private static let maxSQLiteOutputBytes = 24 * 1024
    private static let maxInlinePresetsJSONBytes = 48 * 1024

    private static let blockedSchemeNames: Set<String> = [
        "file",
        "javascript",
        "data",
        "blob",
        "about"
    ]

    private static let blockedPlistFilenames: Set<String> = [
        "cert.p12",
        "pass.txt",
        "embedded.mobileprovision",
        "lcappinfo.plist",
        "lccontainerinfo.plist"
    ]

    // MARK: - Tool Definitions

    static var toolDefinitions: [LCAgentToolDefinition] {
        [
            LCAgentToolDefinition(
                name: "app_lifecycle_manage",
                description: "Manage installed app metadata/Info.plist, clone, export IPA/data/binaries to Documents/Exports/, move between private and App Group storage, lock/hide, or open/build URL schemes and SideStore.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(
                            [
                                "edit_metadata", "replace_info_plist", "reset_metadata",
                                "clone", "export_ipa", "export_data", "export_binaries",
                                "move_to_app_group", "move_to_private",
                                "set_locked", "set_hidden",
                                "open_url_scheme", "open_sidestore", "launch_url"
                            ],
                            "Lifecycle action to execute."
                        ),
                        "bundle_id": prop("string", "Installed app bundle ID or .app folder name."),
                        "name": prop("string", "App display name (fallback if bundle_id omitted)."),
                        "container_folder_name": prop("string", "Container folderName or name (export_ipa with include_data, export_data, launch_url)."),
                        "display_name": prop("string", "New CFBundleDisplayName (edit_metadata)."),
                        "bundle_name": prop("string", "New CFBundleName (edit_metadata)."),
                        "new_bundle_id": prop("string", "New CFBundleIdentifier (edit_metadata)."),
                        "short_version": prop("string", "New CFBundleShortVersionString (edit_metadata)."),
                        "version": prop("string", "Alias for short_version (edit_metadata)."),
                        "build_version": prop("string", "New CFBundleVersion (edit_metadata)."),
                        "minimum_os_version": prop("string", "New MinimumOSVersion (edit_metadata)."),
                        "update_extensions": prop("boolean", "Update PlugIns/*.appex IDs when changing new_bundle_id (default true)."),
                        "update_localized_names": prop("boolean", "Update localized InfoPlist.strings names (default true)."),
                        "resign": prop("boolean", "Re-sign bundle after metadata/Info.plist change (default false)."),
                        "plist_path": prop("string", "Sandbox path (Documents/, StudioProjects/, AppGroup/, tmp/) to plist (replace_info_plist)."),
                        "plist_xml": prop("string", "Raw XML plist string (replace_info_plist)."),
                        "include_data": prop("boolean", "Include container data in exported IPA (export_ipa, default false)."),
                        "binary_paths": stringArrayProp("Optional .dylib/.framework relative paths or names to export (export_binaries; defaults to all)."),
                        "enabled": prop("boolean", "Target state for set_locked / set_hidden."),
                        "url": prop("string", "URL to open (open_url_scheme) or hand off (open_sidestore, launch_url)."),
                        "open": prop("boolean", "For launch_url: also open the generated URL (default false)."),
                        "force_jit": prop("boolean", "Optional jit=true|false parameter (launch_url)."),
                        "lc_scheme": prop("string", "Optional LiveContainer scheme for launch_url (default 'livecontainer')."),
                        "confirm": prop("boolean", "Must be true for replace_info_plist and reset_metadata.")
                    ],
                    required: ["action"]
                )
            ),
            LCAgentToolDefinition(
                name: "container_profile_manage",
                description: "Inspect/update container privacy & device-spoof profiles, run leak audits or autofix, read runtime telemetry, browse/apply the hardware catalog, randomize, and manage profile presets & global default policy.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(
                            [
                                "get", "update", "audit", "autofix", "telemetry",
                                "list_catalog", "apply_hardware", "apply_current_device", "apply_preset", "randomize",
                                "list_presets", "save_preset", "rename_preset", "delete_preset",
                                "set_default_policy", "apply_default_to_all",
                                "export_presets_json", "import_presets_json"
                            ],
                            "Container profile action."
                        ),
                        "bundle_id": prop("string", "Installed app bundle ID or .app folder name."),
                        "name": prop("string", "App display name (fallback if bundle_id omitted)."),
                        "container_folder_name": prop("string", "Container folderName or name (defaults to selected container)."),
                        "updates_json": prop("string", "JSON object of LCContainer profile keys/values for 'update' (camelCase or snake_case; use null in spoofFeatureOverrides to reset a key)."),
                        "model": prop("string", "Catalog variantId, hwMachine (e.g. 'iPhone19,3'), or marketingName (apply_hardware)."),
                        "os_version": prop("string", "Optional iOS/iPadOS version override such as '27.2' (apply_hardware)."),
                        "is_pad": prop("boolean", "Optional idiom override for 'randomize' (defaults to host idiom)."),
                        "preset_id": prop("string", "Preset ID or name (apply_preset, rename_preset, delete_preset, set_default_policy)."),
                        "preset_name": prop("string", "Preset name (save_preset, rename_preset)."),
                        "mode": enumProp(["off", "randomCoherentPhone", "preset"], "Global default new-container policy (set_default_policy)."),
                        "presets_json": prop("string", "JSON array of custom presets (import_presets_json)."),
                        "replace_existing": prop("boolean", "Replace all existing custom presets on import_presets_json (requires confirm=true; default false appends)."),
                        "confirm": prop("boolean", "Must be true for delete_preset, apply_default_to_all, and import_presets_json with replace_existing=true.")
                    ],
                    required: ["action"]
                )
            ),
            LCAgentToolDefinition(
                name: "app_query_sqlite",
                description: "Strictly read-only SQLite inspection for a database inside an app's data container or bundle: list tables/views, read paginated rows, or execute a single read-only SQL statement.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["tables", "rows", "query"], "SQLite inspection action."),
                        "bundle_id": prop("string", "Installed app bundle ID or .app folder name."),
                        "name": prop("string", "App display name (fallback if bundle_id omitted)."),
                        "container_folder_name": prop("string", "Container folderName or name when scope='data' (defaults to selected container)."),
                        "scope": enumProp(["data", "bundle"], "Root directory: 'data' (default) or 'bundle'."),
                        "path": prop("string", "Relative path to the SQLite database inside the root (e.g. 'Documents/app.sqlite')."),
                        "table": prop("string", "Table or view name (required for 'rows')."),
                        "sql": prop("string", "Single read-only SQL query (required for 'query')."),
                        "limit": prop("integer", "Max rows to return (default 50, max 200)."),
                        "offset": prop("integer", "Row offset for 'rows' (default 0).")
                    ],
                    required: ["action", "path"]
                )
            ),
            LCAgentToolDefinition(
                name: "livecontainer_settings",
                description: "Read/update allowlisted LiveContainer settings (global, multitask, JIT, dev, developer_mode), manage app sort order, signing certificates (import_certificate, import_builtin_sidestore_cert, remove_certificate), multi-LC launch priority & IPA builder, developer exports (export_dyld, export_main_bundle), and maintenance actions (clear_notifications, reset_symbol_offsets, move_app_group, move_dangling_folders, wipe_guest_keychain, nuke_sidestore).",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(
                            [
                                "get", "set", "sort_get", "sort_set",
                                "multi_lc_priority", "multi_lc_build_ipa",
                                "import_certificate", "import_builtin_sidestore_cert", "remove_certificate",
                                "nuke_sidestore", "export_dyld", "export_main_bundle",
                                "clear_notifications", "reset_symbol_offsets",
                                "move_app_group", "move_dangling_folders", "wipe_guest_keychain"
                            ],
                            "Settings, certificate, export, or maintenance action."
                        ),
                        "key": prop("string", "Allowlisted setting key (including 'developer_mode' and 'LCKeepMinimizedAppsActive') for 'set', or optional filter for 'get'."),
                        "value": prop("string", "Setting value as string (for 'set'; bools 'true'/'false', enums by name or int)."),
                        "settings": .object([
                            "type": .string("array"),
                            "description": .string("Batch of {key, value} pairs for 'set'."),
                            "items": .object([
                                "type": .string("object"),
                                "properties": .object([
                                    "key": prop("string", "Allowlisted setting key."),
                                    "value": prop("string", "Setting value as string.")
                                ]),
                                "required": .array([.string("key"), .string("value")])
                            ])
                        ]),
                        "p12_path": prop("string", "Sandbox path (Documents/, StudioProjects/, AppGroup/, tmp/) to a .p12 signing certificate (for 'import_certificate')."),
                        "password": prop("string", "Signing certificate .p12 password (for 'import_certificate'; never echoed back)."),
                        "sort_type": enumProp(
                            ["default", "alphabetical", "reverse_alphabetical", "last_launched", "installationDate", "custom"],
                            "App list sort order (sort_set)."
                        ),
                        "custom_order": stringArrayProp("Ordered '<bundleId>:<relativeBundlePath>' entries (sort_set)."),
                        "schemes": stringArrayProp("Ordered LiveContainer schemes to save (multi_lc_priority; omit to read)."),
                        "lc_name": enumProp(["LiveContainer2", "LiveContainer3"], "Secondary LiveContainer bundle name (multi_lc_build_ipa, default 'LiveContainer2')."),
                        "open_in_sidestore": prop("boolean", "Hand built IPA to built-in SideStore (multi_lc_build_ipa, default false)."),
                        "direction": enumProp(["private_to_shared", "shared_to_private"], "Direction for move_app_group."),
                        "confirm": prop("boolean", "Must be true for remove_certificate, nuke_sidestore, clear_notifications, reset_symbol_offsets, move_app_group, move_dangling_folders, and wipe_guest_keychain.")
                    ],
                    required: ["action"]
                )
            ),
            LCAgentToolDefinition(
                name: "jit_status",
                description: "Inspect Built-In Standalone JIT status: active session state, PID/bundle/mode, selected JIT enabler, TXM requirement, pairing/loopback readiness, last error, and recent JIT logs.",
                inputSchema: schema(
                    properties: [
                        "tail": prop("integer", "Maximum number of recent JIT log lines to include (default 20, max 100).")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "jit_list_external_apps",
                description: "List external sideloaded/installed apps on this device available for Built-In Standalone JIT launch via RemotePairing.",
                inputSchema: schema(
                    properties: [
                        "cached_only": prop("boolean", "Return the already-loaded list without querying the device (default false)."),
                        "include_system": prop("boolean", "Include Apple system apps in the output (default false)."),
                        "query": prop("string", "Optional case-insensitive filter matching display name or bundle ID.")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "jit_launch_external_app",
                description: "Launch an external installed app suspended and enable Built-In Standalone JIT (TXM brk #0xf00d or CS_DEBUGGED) over RemotePairing. Blocks self-attaching to LiveContainer's own bundle ID.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier of the external installed app to launch with JIT."),
                        "display_name": prop("string", "Optional display name shown in status/logs.")
                    ],
                    required: ["bundle_id"]
                )
            ),
            LCAgentToolDefinition(
                name: "jit_detach",
                description: "Detach the active Built-In Standalone JIT debug session and stop background keep-alive.",
                inputSchema: schema(
                    properties: [:],
                    required: []
                )
            )
        ]
    }

    // MARK: - Execution Dispatcher

    static func execute(
        toolCall: LCAgentToolCall,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome? {
        let args = toolCall.decodedArguments() ?? [:]

        switch toolCall.name {
        case "app_lifecycle_manage":
            return await executeAppLifecycleManage(args: args, progressHandler: progressHandler)
        case "container_profile_manage":
            return await executeContainerProfileManage(args: args)
        case "app_query_sqlite":
            return await executeAppQuerySQLite(args: args)
        case "livecontainer_settings":
            return await executeLiveContainerSettings(args: args, progressHandler: progressHandler)
        case "jit_status":
            return await executeJITStatus(args: args)
        case "jit_list_external_apps":
            return await executeJITListExternalApps(args: args, progressHandler: progressHandler)
        case "jit_launch_external_app":
            return await executeJITLaunchExternalApp(args: args, progressHandler: progressHandler)
        case "jit_detach":
            return await executeJITDetach()
        default:
            return nil
        }
    }

    // MARK: - 1. app_lifecycle_manage

    @MainActor
    private static func executeAppLifecycleManage(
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

    // MARK: - 2. container_profile_manage

    @MainActor
    private static func executeContainerProfileManage(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        switch action {
        case "list_catalog":
            return profileListCatalog()
        case "list_presets":
            return profileListPresets()
        case "rename_preset":
            return profileRenamePreset(args: args)
        case "delete_preset":
            return profileDeletePreset(args: args)
        case "set_default_policy":
            return profileSetDefaultPolicy(args: args)
        case "apply_default_to_all":
            return profileApplyDefaultToAll(args: args)
        case "export_presets_json":
            return profileExportPresetsJSON()
        case "import_presets_json":
            return profileImportPresetsJSON(args: args)
        case "get", "update", "audit", "autofix", "telemetry", "apply_hardware", "apply_current_device", "apply_preset", "randomize", "save_preset":
            return await executeContainerTargetedProfileAction(action: action, args: args)
        default:
            return errorOutcome("Unknown container_profile_manage action '\(action)'.")
        }
    }

    @MainActor
    private static func executeContainerTargetedProfileAction(
        action: String,
        args: [String: LCJSONValue]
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

        let stopAccess: () -> Void
        do {
            (_, stopAccess) = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
        } catch {
            return errorOutcome("Unable to access container '\(container.name)': \(error.localizedDescription)")
        }
        defer { stopAccess() }

        container.loadName()

        switch action {
        case "get":
            return profileGet(app: app, container: container)
        case "telemetry":
            return profileTelemetry(container: container)
        case "audit":
            let report = LCProfileLeakAnalyzer.analyze(
                container: container,
                dontInjectModuleLoader: app.uiDontInjectModuleLoader,
                dontLoadModuleLoader: app.uiDontLoadModuleLoader
            )
            return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: formatAuditReport(report, container: container)))
        case "save_preset":
            let presetName = trimmedArg(args, "preset_name")
            guard !presetName.isEmpty else {
                return errorOutcome("save_preset requires a non-empty 'preset_name'.")
            }
            let saved = LCProfilePresetStore.shared.saveCustomPreset(name: presetName, from: container)
            return LCAgentToolExecutionOutcome(content: "Saved custom preset '\(saved.name)' (id: \(saved.id), \(saved.subtitle)).")
        default:
            break
        }

        // Mutating container profile actions
        if let busy = containerInUseError(app: app, container: container, in: model) {
            return errorOutcome(busy)
        }

        switch action {
        case "update":
            return profileUpdate(args: args, app: app, container: container)
        case "autofix":
            let before = LCProfileLeakAnalyzer.analyze(
                container: container,
                dontInjectModuleLoader: app.uiDontInjectModuleLoader,
                dontLoadModuleLoader: app.uiDontLoadModuleLoader
            )
            LCProfileLeakAnalyzer.autoFixCoherence(for: container)
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            let after = LCProfileLeakAnalyzer.analyze(
                container: container,
                dontInjectModuleLoader: app.uiDontInjectModuleLoader,
                dontLoadModuleLoader: app.uiDontLoadModuleLoader
            )
            let summary = "Auto-fixed coherence for '\(container.name)'.\nBefore: \(before.status.title) (\(before.findings.count) finding(s))\nAfter:  \(after.status.title) (\(after.findings.count) finding(s))\n\n\(formatAuditReport(after, container: container))"
            return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: summary))
        case "apply_hardware":
            let query = trimmedArg(args, "model")
            guard !query.isEmpty else {
                return errorOutcome("apply_hardware requires 'model' (variantId, hwMachine, or marketingName).")
            }
            guard let spec = matchHardwareSpec(query) else {
                let sample = LCDeviceModelSpec.all.map(\.variantId).joined(separator: ", ")
                return errorOutcome("Hardware model '\(query)' not found. Available variantIds: \(sample)")
            }
            let osOverride = trimmedArg(args, "os_version")
            if !osOverride.isEmpty && !LCContainerView.isValidSystemVersion(osOverride) {
                return errorOutcome("Invalid os_version '\(osOverride)'. Expected format like '27', '27.2', or '27.2.1'.")
            }
            container.spoofProfileEnabled = true
            container.applyHardwareSpec(spec, osVersionOverride: osOverride.isEmpty ? nil : osOverride)
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            return LCAgentToolExecutionOutcome(content: "Applied hardware '\(spec.marketingName)' (\(spec.variantId), \(spec.shortSummary), \(container.spoofSystemName) \(container.spoofSystemVersion)) to '\(container.name)'.")
        case "apply_current_device":
            container.spoofProfileEnabled = true
            applyCurrentDeviceProfileValues(to: container)
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            return LCAgentToolExecutionOutcome(
                content: "Applied current host device profile values to '\(container.name)': \(container.spoofDeviceName) (\(container.spoofHardwareModel) / \(container.spoofBoardModel)), \(container.spoofSystemName) \(container.spoofSystemVersion), locale \(container.spoofLocaleIdentifier), tz \(container.spoofTimeZoneIdentifier), GPU \(container.spoofGPUName), IDFV \(container.spoofedIdentifier ?? "none")."
            )
        case "apply_preset":
            let query = trimmedArg(args, "preset_id")
            guard !query.isEmpty else {
                return errorOutcome("apply_preset requires 'preset_id' (preset ID or name).")
            }
            guard let preset = matchPreset(query) else {
                let sample = LCProfilePresetStore.shared.allPresets.map(\.id).joined(separator: ", ")
                return errorOutcome("Preset '\(query)' not found. Available: \(sample)")
            }
            preset.apply(to: container)
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            return LCAgentToolExecutionOutcome(content: "Applied preset '\(preset.name)' (\(preset.id)) to '\(container.name)' with fresh unique identifiers.")
        case "randomize":
            let isPad = args["is_pad"]?.boolValue
            container.spoofProfileEnabled = true
            LCContainerView.applyRandomDeviceProfile(to: container, isPad: isPad)
            container.spoofWebCanvasSeed = String(format: "0x%08X", UInt32.random(in: 1...UInt32.max))
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            return LCAgentToolExecutionOutcome(content: "Randomized coherent profile for '\(container.name)': \(container.spoofDeviceName) (\(container.spoofHardwareModel) / \(container.spoofBoardModel)), \(container.spoofSystemName) \(container.spoofSystemVersion), locale \(container.spoofLocaleIdentifier), tz \(container.spoofTimeZoneIdentifier), IDFV \(container.spoofedIdentifier ?? "none").")
        default:
            return errorOutcome("Unsupported action '\(action)'.")
        }
    }

    @MainActor
    private static func profileGet(app: LCAppModel, container: LCContainer) -> LCAgentToolExecutionOutcome {
        var dict: [String: Any] = [:]
        dict["app"] = app.displayName
        dict["bundleIdentifier"] = app.bundleIdentifier
        dict["dontInjectModuleLoader"] = app.uiDontInjectModuleLoader
        dict["folderName"] = container.folderName
        dict["name"] = container.name
        dict["isShared"] = container.isShared
        dict["isExternal"] = container.storageBookMark != nil
        dict["isolateAppGroup"] = container.isolateAppGroup
        dict["isolateWebViewData"] = container.isolateWebViewData
        dict["strictTestMode"] = container.strictTestMode
        dict["strictAutoWipeOnExit"] = container.strictAutoWipeOnExit
        dict["blockDeviceInfoReads"] = container.blockDeviceInfoReads
        dict["spoofProfileEnabled"] = container.spoofProfileEnabled
        dict["spoofIdentifierForVendor"] = container.spoofIdentifierForVendor
        dict["spoofedIdentifier"] = container.spoofedIdentifier ?? ""
        dict["rotateSpoofProfileOnLaunch"] = container.rotateSpoofProfileOnLaunch
        dict["rotateOSMajorVersions"] = container.rotateOSMajorVersions
        dict["rotateUsesRealDeviceTemplates"] = container.rotateUsesRealDeviceTemplates

        var categories: [String: Bool] = [:]
        categories["spoofIdentityCategoryEnabled"] = container.spoofIdentityCategoryEnabled
        categories["spoofSystemCategoryEnabled"] = container.spoofSystemCategoryEnabled
        categories["spoofDisplayCategoryEnabled"] = container.spoofDisplayCategoryEnabled
        categories["spoofLocaleCategoryEnabled"] = container.spoofLocaleCategoryEnabled
        categories["spoofBatteryCategoryEnabled"] = container.spoofBatteryCategoryEnabled
        categories["spoofTelephonyCategoryEnabled"] = container.spoofTelephonyCategoryEnabled
        categories["spoofNetworkHeadersCategoryEnabled"] = container.spoofNetworkHeadersCategoryEnabled
        categories["spoofAccessibilityCategoryEnabled"] = container.spoofAccessibilityCategoryEnabled
        categories["spoofStorageCategoryEnabled"] = container.spoofStorageCategoryEnabled
        categories["spoofNetworkEnvironmentCategoryEnabled"] = container.spoofNetworkEnvironmentCategoryEnabled
        categories["spoofAudioCategoryEnabled"] = container.spoofAudioCategoryEnabled
        categories["spoofGraphicsCategoryEnabled"] = container.spoofGraphicsCategoryEnabled
        categories["spoofWebViewCategoryEnabled"] = container.spoofWebViewCategoryEnabled
        categories["spoofAppPrivacyCategoryEnabled"] = container.spoofAppPrivacyCategoryEnabled
        categories["spoofSensorsAndUserDataCategoryEnabled"] = container.spoofSensorsAndUserDataCategoryEnabled
        dict["categories"] = categories

        dict["spoofDeviceVariantId"] = container.spoofDeviceVariantId
        dict["spoofDeviceName"] = container.spoofDeviceName
        dict["spoofDeviceModel"] = container.spoofDeviceModel
        dict["spoofHardwareModel"] = container.spoofHardwareModel
        dict["spoofBoardModel"] = container.spoofBoardModel
        dict["spoofHostName"] = container.spoofHostName
        dict["spoofSystemName"] = container.spoofSystemName
        dict["spoofSystemVersion"] = container.spoofSystemVersion
        dict["spoofKernelVersion"] = container.spoofKernelVersion
        dict["spoofBootTime"] = container.spoofBootTime
        dict["spoofCPUType"] = container.spoofCPUType
        dict["spoofCPUSubtype"] = container.spoofCPUSubtype
        dict["spoofProcessorCount"] = container.spoofProcessorCount
        dict["spoofPhysicalMemory"] = container.spoofPhysicalMemory
        dict["spoofThermalState"] = container.spoofThermalState
        dict["spoofLocaleIdentifier"] = container.spoofLocaleIdentifier
        dict["spoofTimeZoneIdentifier"] = container.spoofTimeZoneIdentifier
        dict["spoofBatteryLevel"] = container.spoofBatteryLevel
        dict["spoofBatteryState"] = container.spoofBatteryState
        dict["spoofLowPowerModeEnabled"] = container.spoofLowPowerModeEnabled
        dict["spoofSubscriberIdentifier"] = container.spoofSubscriberIdentifier
        dict["spoofSubscriberCarrierTokenBase64"] = container.spoofSubscriberCarrierTokenBase64
        dict["spoofSubscriberSIMInsertedEnabled"] = container.spoofSubscriberSIMInsertedEnabled
        dict["spoofSubscriberSIMInserted"] = container.spoofSubscriberSIMInserted
        dict["spoofRadioAccessTechnology"] = container.spoofRadioAccessTechnology
        dict["spoofScreenWidth"] = container.spoofScreenWidth
        dict["spoofScreenHeight"] = container.spoofScreenHeight
        dict["spoofScreenScale"] = container.spoofScreenScale
        dict["spoofScreenNativeScale"] = container.spoofScreenNativeScale
        dict["spoofMaximumFramesPerSecond"] = container.spoofMaximumFramesPerSecond
        dict["spoofScreenBrightness"] = container.spoofScreenBrightness
        dict["spoofUserInterfaceStyle"] = container.spoofUserInterfaceStyle
        dict["spoofAccessibilityContrast"] = container.spoofAccessibilityContrast
        dict["spoofDisplayGamut"] = container.spoofDisplayGamut
        dict["spoofHorizontalSizeClass"] = container.spoofHorizontalSizeClass
        dict["spoofVerticalSizeClass"] = container.spoofVerticalSizeClass
        dict["spoofPreferredContentSizeCategory"] = container.spoofPreferredContentSizeCategory
        dict["spoofSafeAreaTop"] = container.spoofSafeAreaTop
        dict["spoofSafeAreaLeft"] = container.spoofSafeAreaLeft
        dict["spoofSafeAreaBottom"] = container.spoofSafeAreaBottom
        dict["spoofSafeAreaRight"] = container.spoofSafeAreaRight
        dict["spoofStorageTotalCapacity"] = container.spoofStorageTotalCapacity
        dict["spoofStorageAvailableCapacity"] = container.spoofStorageAvailableCapacity
        dict["spoofStorageVolumeName"] = container.spoofStorageVolumeName
        dict["spoofStorageVolumeUUID"] = container.spoofStorageVolumeUUID
        dict["spoofStorageFileCreationTime"] = container.spoofStorageFileCreationTime
        dict["spoofStorageVolumeCreationTime"] = container.spoofStorageVolumeCreationTime
        dict["spoofGPUName"] = container.spoofGPUName
        dict["spoofGPUWorkingSetSize"] = container.spoofGPUWorkingSetSize
        dict["spoofGraphicsSupportsRayTracing"] = container.spoofGraphicsSupportsRayTracing
        dict["spoofGraphicsSupportsAllFamilies"] = container.spoofGraphicsSupportsAllFamilies
        dict["spoofAudioOutputVolume"] = container.spoofAudioOutputVolume
        dict["spoofAudioSampleRate"] = container.spoofAudioSampleRate
        dict["spoofAudioOutputLatency"] = container.spoofAudioOutputLatency
        dict["spoofAudioInputLatency"] = container.spoofAudioInputLatency
        dict["spoofAudioOtherPlaying"] = container.spoofAudioOtherPlaying
        dict["spoofAudioOutputChannels"] = container.spoofAudioOutputChannels
        dict["spoofAudioInputChannels"] = container.spoofAudioInputChannels
        dict["spoofCustomUserAgent"] = container.spoofCustomUserAgent
        dict["spoofWebGLVendor"] = container.spoofWebGLVendor
        dict["spoofWebGLRenderer"] = container.spoofWebGLRenderer
        dict["spoofWebCanvasSeed"] = container.spoofWebCanvasSeed
        dict["spoofWebColorDepth"] = container.spoofWebColorDepth
        dict["spoofFeatureOverrides"] = container.spoofFeatureOverrides
        dict["hasTelemetry"] = container.loadTelemetrySnapshot() != nil

        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to serialize container profile.")
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: text))
    }

    @MainActor
    private static func profileTelemetry(container: LCContainer) -> LCAgentToolExecutionOutcome {
        guard let t = container.loadTelemetrySnapshot() else {
            return LCAgentToolExecutionOutcome(content: "No runtime profile telemetry recorded yet for '\(container.name)'.")
        }
        let lines = [
            "Telemetry for '\(container.name)' [\(container.folderName)]:",
            "- spoofProfileEnabled: \(t.spoofProfileEnabled)",
            "- blockDeviceInfoReads: \(t.blockDeviceInfoReads)",
            "- realHostMachine: \(t.realHostMachine)",
            "- spoofedHardwareModel: \(t.spoofedHardwareModel)",
            "- spoofedBoardModel: \(t.spoofedBoardModel)",
            "- spoofedSystemVersion: \(t.spoofedSystemVersion)",
            "- hardwareInterceptions: \(t.hardwareInterceptions)",
            "- networkInterceptions: \(t.networkInterceptions)",
            "- webkitInterceptions: \(t.webkitInterceptions)",
            "- totalInterceptions: \(t.totalInterceptions)",
            "- updatedAt: \(formatDate(t.updatedAt))"
        ]
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")))
    }

    @MainActor
    private struct ProfileMutation {
        let label: String
        let apply: @MainActor (LCContainer) -> String
    }

    private enum FeatureOverrideOp: Sendable {
        case set(Bool)
        case reset
    }

    @MainActor
    private static func profileUpdate(
        args: [String: LCJSONValue],
        app: LCAppModel,
        container: LCContainer
    ) -> LCAgentToolExecutionOutcome {
        let rawJSON = trimmedArg(args, "updates_json")
        guard !rawJSON.isEmpty, let data = rawJSON.data(using: .utf8) else {
            return errorOutcome("update requires a JSON object string in 'updates_json'.")
        }
        let updates: [String: LCJSONValue]
        do {
            updates = try JSONDecoder().decode([String: LCJSONValue].self, from: data)
        } catch {
            return errorOutcome("Invalid updates_json: \(error.localizedDescription)")
        }
        guard !updates.isEmpty else {
            return errorOutcome("updates_json object is empty.")
        }

        var mutations: [ProfileMutation] = []
        var errors: [String] = []
        var proposedRotate = container.rotateSpoofProfileOnLaunch
        var proposedRotateMajors = container.rotateOSMajorVersions
        var proposedTotalStorage = container.spoofStorageTotalCapacity
        var proposedAvailStorage = container.spoofStorageAvailableCapacity
        var hardwareModelUpdated = false
        var variantIdUpdated = false

        for (rawKey, val) in updates.sorted(by: { $0.key < $1.key }) {
            let norm = canonicalKey(rawKey)
            if let mutation = buildProfileBoolMutation(norm: norm, rawKey: rawKey, val: val, errors: &errors) {
                if norm == "rotatespoofprofileonlaunch", let b = val.boolValue { proposedRotate = b }
                mutations.append(mutation)
                continue
            }
            if let mutation = buildProfileStringMutation(norm: norm, rawKey: rawKey, val: val, errors: &errors) {
                if norm == "rotateosmajorversions", let s = val.stringValue { proposedRotateMajors = s }
                if norm == "spoofhardwaremodel" { hardwareModelUpdated = true }
                if norm == "spoofdevicevariantid" { variantIdUpdated = true }
                mutations.append(mutation)
                continue
            }
            if let mutation = buildProfileNumericMutation(norm: norm, rawKey: rawKey, val: val, errors: &errors) {
                if norm == "spoofstoragetotalcapacity", let n = exactInt64(val) { proposedTotalStorage = n }
                if norm == "spoofstorageavailablecapacity", let n = exactInt64(val) { proposedAvailStorage = n }
                mutations.append(mutation)
                continue
            }
            if norm == "spooffeatureoverrides" {
                guard let obj = val.objectValue else {
                    errors.append("\(rawKey): expected JSON object of {featureKey: bool|null}.")
                    continue
                }
                var parsed: [String: FeatureOverrideOp] = [:]
                for (fk, fv) in obj {
                    if fk.isEmpty || fk.contains("\0") {
                        errors.append("\(rawKey): invalid feature key '\(fk)'.")
                        continue
                    }
                    if case .null = fv {
                        parsed[fk] = .reset
                    } else if let b = fv.boolValue {
                        parsed[fk] = .set(b)
                    } else {
                        errors.append("\(rawKey).\(fk): expected boolean or null.")
                    }
                }
                let finalParsed = parsed
                mutations.append(ProfileMutation(label: "spoofFeatureOverrides") { c in
                    for (fk, op) in finalParsed {
                        switch op {
                        case .set(let b): c.spoofFeatureOverrides[fk] = b
                        case .reset: c.spoofFeatureOverrides.removeValue(forKey: fk)
                        }
                    }
                    return "spoofFeatureOverrides: updated \(finalParsed.count) key(s)"
                })
                continue
            }
            if !errors.contains(where: { $0.hasPrefix("\(rawKey):") }) {
                errors.append("\(rawKey): unknown container profile field.")
            }
        }

        if proposedRotate && LCContainerView.parseRotationOSMajors(proposedRotateMajors) == nil {
            errors.append("rotateOSMajorVersions: must be comma-separated integers 1...99 when rotateSpoofProfileOnLaunch is true (e.g. '26,27').")
        }
        if proposedAvailStorage > proposedTotalStorage {
            errors.append("spoofStorageAvailableCapacity (\(proposedAvailStorage)) cannot exceed spoofStorageTotalCapacity (\(proposedTotalStorage)).")
        }

        if !errors.isEmpty {
            return errorOutcome("Profile update rejected (no changes applied):\n" + errors.map { "- \($0)" }.joined(separator: "\n"))
        }

        var changes = mutations.map { $0.apply(container) }
        if container.strictTestMode {
            container.isolateAppGroup = true
            container.isolateWebViewData = true
            container.blockDeviceInfoReads = true
        }
        if hardwareModelUpdated && !variantIdUpdated && !container.spoofDeviceVariantId.isEmpty,
           let spec = LCDeviceModelSpec.find(variantId: container.spoofDeviceVariantId),
           spec.hwMachine != container.spoofHardwareModel {
            container.spoofDeviceVariantId = ""
            changes.append("spoofDeviceVariantId: cleared (mismatched updated spoofHardwareModel)")
        }

        do {
            try persistContainerProfile(app: app, container: container)
        } catch {
            return errorOutcome(error.localizedDescription)
        }
        return LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(
                from: "Updated profile for '\(container.name)':\n" + changes.map { "- \($0)" }.joined(separator: "\n")
            )
        )
    }

    @MainActor
    private static let profileBoolKeyPaths: [String: (String, ReferenceWritableKeyPath<LCContainer, Bool>)] = [
        "isolateappgroup": ("isolateAppGroup", \.isolateAppGroup),
        "isolatewebviewdata": ("isolateWebViewData", \.isolateWebViewData),
        "spoofidentifierforvendor": ("spoofIdentifierForVendor", \.spoofIdentifierForVendor),
        "stricttestmode": ("strictTestMode", \.strictTestMode),
        "strictautowipeonexit": ("strictAutoWipeOnExit", \.strictAutoWipeOnExit),
        "blockdeviceinforeads": ("blockDeviceInfoReads", \.blockDeviceInfoReads),
        "spoofprofileenabled": ("spoofProfileEnabled", \.spoofProfileEnabled),
        "rotatespoofprofileonlaunch": ("rotateSpoofProfileOnLaunch", \.rotateSpoofProfileOnLaunch),
        "rotateusesrealdevicetemplates": ("rotateUsesRealDeviceTemplates", \.rotateUsesRealDeviceTemplates),
        "spoofidentitycategoryenabled": ("spoofIdentityCategoryEnabled", \.spoofIdentityCategoryEnabled),
        "spoofsystemcategoryenabled": ("spoofSystemCategoryEnabled", \.spoofSystemCategoryEnabled),
        "spoofdisplaycategoryenabled": ("spoofDisplayCategoryEnabled", \.spoofDisplayCategoryEnabled),
        "spooflocalecategoryenabled": ("spoofLocaleCategoryEnabled", \.spoofLocaleCategoryEnabled),
        "spoofbatterycategoryenabled": ("spoofBatteryCategoryEnabled", \.spoofBatteryCategoryEnabled),
        "spooftelephonycategoryenabled": ("spoofTelephonyCategoryEnabled", \.spoofTelephonyCategoryEnabled),
        "spoofnetworkheaderscategoryenabled": ("spoofNetworkHeadersCategoryEnabled", \.spoofNetworkHeadersCategoryEnabled),
        "spoofaccessibilitycategoryenabled": ("spoofAccessibilityCategoryEnabled", \.spoofAccessibilityCategoryEnabled),
        "spoofstoragecategoryenabled": ("spoofStorageCategoryEnabled", \.spoofStorageCategoryEnabled),
        "spoofnetworkenvironmentcategoryenabled": ("spoofNetworkEnvironmentCategoryEnabled", \.spoofNetworkEnvironmentCategoryEnabled),
        "spoofaudiocategoryenabled": ("spoofAudioCategoryEnabled", \.spoofAudioCategoryEnabled),
        "spoofgraphicscategoryenabled": ("spoofGraphicsCategoryEnabled", \.spoofGraphicsCategoryEnabled),
        "spoofwebviewcategoryenabled": ("spoofWebViewCategoryEnabled", \.spoofWebViewCategoryEnabled),
        "spoofappprivacycategoryenabled": ("spoofAppPrivacyCategoryEnabled", \.spoofAppPrivacyCategoryEnabled),
        "spoofsensorsanduserdatacategoryenabled": ("spoofSensorsAndUserDataCategoryEnabled", \.spoofSensorsAndUserDataCategoryEnabled),
        "spooflowpowermodeenabled": ("spoofLowPowerModeEnabled", \.spoofLowPowerModeEnabled),
        "spoofsubscribersiminsertedenabled": ("spoofSubscriberSIMInsertedEnabled", \.spoofSubscriberSIMInsertedEnabled),
        "spoofsubscribersiminserted": ("spoofSubscriberSIMInserted", \.spoofSubscriberSIMInserted),
        "spoofaudiootherplaying": ("spoofAudioOtherPlaying", \.spoofAudioOtherPlaying),
        "spoofgraphicssupportsraytracing": ("spoofGraphicsSupportsRayTracing", \.spoofGraphicsSupportsRayTracing),
        "spoofgraphicssupportsallfamilies": ("spoofGraphicsSupportsAllFamilies", \.spoofGraphicsSupportsAllFamilies)
    ]

    @MainActor
    private static let profilePlainStringKeyPaths: [String: (String, ReferenceWritableKeyPath<LCContainer, String>)] = [
        "rotateosmajorversions": ("rotateOSMajorVersions", \.rotateOSMajorVersions),
        "spoofdevicevariantid": ("spoofDeviceVariantId", \.spoofDeviceVariantId),
        "spoofdevicename": ("spoofDeviceName", \.spoofDeviceName),
        "spoofdevicemodel": ("spoofDeviceModel", \.spoofDeviceModel),
        "spoofsystemname": ("spoofSystemName", \.spoofSystemName),
        "spoofsubscriberidentifier": ("spoofSubscriberIdentifier", \.spoofSubscriberIdentifier),
        "spoofradioaccesstechnology": ("spoofRadioAccessTechnology", \.spoofRadioAccessTechnology),
        "spoofhardwaremodel": ("spoofHardwareModel", \.spoofHardwareModel),
        "spoofhostname": ("spoofHostName", \.spoofHostName),
        "spoofboardmodel": ("spoofBoardModel", \.spoofBoardModel),
        "spoofpreferredcontentsizecategory": ("spoofPreferredContentSizeCategory", \.spoofPreferredContentSizeCategory),
        "spoofgpuname": ("spoofGPUName", \.spoofGPUName),
        "spoofstoragevolumename": ("spoofStorageVolumeName", \.spoofStorageVolumeName),
        "spoofstoragevolumeuuid": ("spoofStorageVolumeUUID", \.spoofStorageVolumeUUID),
        "spoofcustomuseragent": ("spoofCustomUserAgent", \.spoofCustomUserAgent),
        "spoofwebglvendor": ("spoofWebGLVendor", \.spoofWebGLVendor),
        "spoofwebglrenderer": ("spoofWebGLRenderer", \.spoofWebGLRenderer),
        "spoofwebcanvasseed": ("spoofWebCanvasSeed", \.spoofWebCanvasSeed)
    ]

    @MainActor
    private static func buildProfileBoolMutation(
        norm: String,
        rawKey: String,
        val: LCJSONValue,
        errors: inout [String]
    ) -> ProfileMutation? {
        guard let (name, kp) = profileBoolKeyPaths[norm] else { return nil }
        guard let next = val.boolValue else {
            errors.append("\(rawKey): expected boolean.")
            return nil
        }
        return ProfileMutation(label: name) { c in
            let prev = c[keyPath: kp]
            c[keyPath: kp] = next
            return prev == next ? "\(name): \(next) (unchanged)" : "\(name): \(prev) -> \(next)"
        }
    }

    @MainActor
    private static func buildProfileStringMutation(
        norm: String,
        rawKey: String,
        val: LCJSONValue,
        errors: inout [String]
    ) -> ProfileMutation? {
        if norm == "spoofedidentifier" || norm == "spoofedidentifierforvendor" {
            if case .null = val {
                return ProfileMutation(label: "spoofedIdentifier") { c in
                    c.spoofedIdentifier = nil
                    return "spoofedIdentifier: cleared"
                }
            }
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected UUID string or null.")
                return nil
            }
            if raw.isEmpty {
                return ProfileMutation(label: "spoofedIdentifier") { c in
                    c.spoofedIdentifier = nil
                    return "spoofedIdentifier: cleared"
                }
            }
            guard let uuid = UUID(uuidString: raw) else {
                errors.append("\(rawKey): invalid UUID '\(raw)'.")
                return nil
            }
            let normalized = uuid.uuidString
            return ProfileMutation(label: "spoofedIdentifier") { c in
                let prev = c.spoofedIdentifier ?? "nil"
                c.spoofedIdentifier = normalized
                return "spoofedIdentifier: \(prev) -> \(normalized)"
            }
        }

        if let (name, kp) = profilePlainStringKeyPaths[norm] {
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected string.")
                return nil
            }
            return ProfileMutation(label: name) { c in
                let prev = c[keyPath: kp]
                c[keyPath: kp] = raw
                return prev == raw ? "\(name): '\(raw)' (unchanged)" : "\(name): '\(prev)' -> '\(raw)'"
            }
        }

        switch norm {
        case "spoofsystemversion":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected string.")
                return nil
            }
            if !raw.isEmpty && !LCContainerView.isValidSystemVersion(raw) {
                errors.append("\(rawKey): must match e.g. '27', '27.2', or '27.2.1'.")
                return nil
            }
            return ProfileMutation(label: "spoofSystemVersion") { c in
                let prev = c.spoofSystemVersion
                c.spoofSystemVersion = raw
                return "spoofSystemVersion: '\(prev)' -> '\(raw)'"
            }
        case "spooflocaleidentifier":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected string.")
                return nil
            }
            let normalized: String
            if raw.isEmpty {
                normalized = ""
            } else if let valid = LCContainerView.normalizedLocaleIdentifier(raw) {
                normalized = valid
            } else {
                errors.append("\(rawKey): invalid locale identifier '\(raw)'.")
                return nil
            }
            return ProfileMutation(label: "spoofLocaleIdentifier") { c in
                let prev = c.spoofLocaleIdentifier
                c.spoofLocaleIdentifier = normalized
                return "spoofLocaleIdentifier: '\(prev)' -> '\(normalized)'"
            }
        case "spooftimezoneidentifier":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected string.")
                return nil
            }
            let normalized: String
            if raw.isEmpty {
                normalized = ""
            } else if let valid = LCContainerView.normalizedTimeZoneIdentifier(raw) {
                normalized = valid
            } else {
                errors.append("\(rawKey): invalid time zone '\(raw)'.")
                return nil
            }
            return ProfileMutation(label: "spoofTimeZoneIdentifier") { c in
                let prev = c.spoofTimeZoneIdentifier
                c.spoofTimeZoneIdentifier = normalized
                return "spoofTimeZoneIdentifier: '\(prev)' -> '\(normalized)'"
            }
        case "spoofsubscribercarriertokenbase64":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) else {
                errors.append("\(rawKey): expected Base64 string.")
                return nil
            }
            if !raw.isEmpty && Data(base64Encoded: raw) == nil {
                errors.append("\(rawKey): invalid Base64.")
                return nil
            }
            return ProfileMutation(label: "spoofSubscriberCarrierTokenBase64") { c in
                c.spoofSubscriberCarrierTokenBase64 = raw
                return "spoofSubscriberCarrierTokenBase64: updated (\(raw.count) chars)"
            }
        case "spoofkernelversion":
            guard let raw = val.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
                errors.append("\(rawKey): expected non-empty string.")
                return nil
            }
            return ProfileMutation(label: "spoofKernelVersion") { c in
                let prev = c.spoofKernelVersion
                c.spoofKernelVersion = raw
                return "spoofKernelVersion: '\(prev)' -> '\(raw)'"
            }
        default:
            return nil
        }
    }

    @MainActor
    private struct DoubleFieldSpec {
        let name: String
        let keyPath: ReferenceWritableKeyPath<LCContainer, Double>
        let min: Double
        let max: Double
        let exclusiveMin: Bool
    }

    @MainActor
    private struct IntFieldSpec {
        let name: String
        let keyPath: ReferenceWritableKeyPath<LCContainer, Int>
        let min: Int
        let max: Int
    }

    @MainActor
    private struct Int64FieldSpec {
        let name: String
        let keyPath: ReferenceWritableKeyPath<LCContainer, Int64>
        let min: Int64
    }

    @MainActor
    private static let profileDoubleSpecs: [String: DoubleFieldSpec] = [
        "spoofbatterylevel": .init(name: "spoofBatteryLevel", keyPath: \.spoofBatteryLevel, min: 0, max: 1, exclusiveMin: false),
        "spoofscreenwidth": .init(name: "spoofScreenWidth", keyPath: \.spoofScreenWidth, min: 0, max: 16_384, exclusiveMin: true),
        "spoofscreenheight": .init(name: "spoofScreenHeight", keyPath: \.spoofScreenHeight, min: 0, max: 16_384, exclusiveMin: true),
        "spoofscreenscale": .init(name: "spoofScreenScale", keyPath: \.spoofScreenScale, min: 0, max: 8, exclusiveMin: true),
        "spoofscreennativescale": .init(name: "spoofScreenNativeScale", keyPath: \.spoofScreenNativeScale, min: 0, max: 8, exclusiveMin: true),
        "spoofscreenbrightness": .init(name: "spoofScreenBrightness", keyPath: \.spoofScreenBrightness, min: 0, max: 1, exclusiveMin: false),
        "spoofsafeareatop": .init(name: "spoofSafeAreaTop", keyPath: \.spoofSafeAreaTop, min: 0, max: 1000, exclusiveMin: false),
        "spoofsafearealeft": .init(name: "spoofSafeAreaLeft", keyPath: \.spoofSafeAreaLeft, min: 0, max: 1000, exclusiveMin: false),
        "spoofsafeareabottom": .init(name: "spoofSafeAreaBottom", keyPath: \.spoofSafeAreaBottom, min: 0, max: 1000, exclusiveMin: false),
        "spoofsafearearight": .init(name: "spoofSafeAreaRight", keyPath: \.spoofSafeAreaRight, min: 0, max: 1000, exclusiveMin: false),
        "spoofaudiooutputvolume": .init(name: "spoofAudioOutputVolume", keyPath: \.spoofAudioOutputVolume, min: 0, max: 1, exclusiveMin: false),
        "spoofaudiosamplerate": .init(name: "spoofAudioSampleRate", keyPath: \.spoofAudioSampleRate, min: 0, max: 384_000, exclusiveMin: true),
        "spoofaudiooutputlatency": .init(name: "spoofAudioOutputLatency", keyPath: \.spoofAudioOutputLatency, min: 0, max: 60, exclusiveMin: false),
        "spoofaudioinputlatency": .init(name: "spoofAudioInputLatency", keyPath: \.spoofAudioInputLatency, min: 0, max: 60, exclusiveMin: false)
    ]

    @MainActor
    private static let profileIntSpecs: [String: IntFieldSpec] = [
        "spoofbatterystate": .init(name: "spoofBatteryState", keyPath: \.spoofBatteryState, min: 0, max: 3),
        "spoofcputype": .init(name: "spoofCPUType", keyPath: \.spoofCPUType, min: 1, max: Int.max),
        "spoofcpusubtype": .init(name: "spoofCPUSubtype", keyPath: \.spoofCPUSubtype, min: 0, max: Int.max),
        "spoofprocessorcount": .init(name: "spoofProcessorCount", keyPath: \.spoofProcessorCount, min: 1, max: 256),
        "spoofthermalstate": .init(name: "spoofThermalState", keyPath: \.spoofThermalState, min: 0, max: 3),
        "spoofmaximumframespersecond": .init(name: "spoofMaximumFramesPerSecond", keyPath: \.spoofMaximumFramesPerSecond, min: 1, max: 480),
        "spoofuserinterfacestyle": .init(name: "spoofUserInterfaceStyle", keyPath: \.spoofUserInterfaceStyle, min: 0, max: 2),
        "spoofaccessibilitycontrast": .init(name: "spoofAccessibilityContrast", keyPath: \.spoofAccessibilityContrast, min: 0, max: 2),
        "spoofdisplaygamut": .init(name: "spoofDisplayGamut", keyPath: \.spoofDisplayGamut, min: 0, max: 2),
        "spoofhorizontalsizeclass": .init(name: "spoofHorizontalSizeClass", keyPath: \.spoofHorizontalSizeClass, min: 0, max: 2),
        "spoofverticalsizeclass": .init(name: "spoofVerticalSizeClass", keyPath: \.spoofVerticalSizeClass, min: 0, max: 2),
        "spoofaudiooutputchannels": .init(name: "spoofAudioOutputChannels", keyPath: \.spoofAudioOutputChannels, min: 0, max: 64),
        "spoofaudioinputchannels": .init(name: "spoofAudioInputChannels", keyPath: \.spoofAudioInputChannels, min: 0, max: 64),
        "spoofwebcolordepth": .init(name: "spoofWebColorDepth", keyPath: \.spoofWebColorDepth, min: 1, max: 64)
    ]

    @MainActor
    private static let profileInt64Specs: [String: Int64FieldSpec] = [
        "spoofboottime": .init(name: "spoofBootTime", keyPath: \.spoofBootTime, min: 1),
        "spoofphysicalmemory": .init(name: "spoofPhysicalMemory", keyPath: \.spoofPhysicalMemory, min: 1),
        "spoofstoragetotalcapacity": .init(name: "spoofStorageTotalCapacity", keyPath: \.spoofStorageTotalCapacity, min: 1),
        "spoofstorageavailablecapacity": .init(name: "spoofStorageAvailableCapacity", keyPath: \.spoofStorageAvailableCapacity, min: 0),
        "spoofgpuworkingsetsize": .init(name: "spoofGPUWorkingSetSize", keyPath: \.spoofGPUWorkingSetSize, min: 1),
        "spoofstoragefilecreationtime": .init(name: "spoofStorageFileCreationTime", keyPath: \.spoofStorageFileCreationTime, min: 0),
        "spoofstoragevolumecreationtime": .init(name: "spoofStorageVolumeCreationTime", keyPath: \.spoofStorageVolumeCreationTime, min: 0)
    ]

    @MainActor
    private static func buildProfileNumericMutation(
        norm: String,
        rawKey: String,
        val: LCJSONValue,
        errors: inout [String]
    ) -> ProfileMutation? {
        if let spec = profileDoubleSpecs[norm] {
            guard let num = val.doubleValue, num.isFinite else {
                errors.append("\(rawKey): expected finite number.")
                return nil
            }
            let minOK = spec.exclusiveMin ? (num > spec.min) : (num >= spec.min)
            guard minOK && num <= spec.max else {
                let op = spec.exclusiveMin ? ">" : ">="
                errors.append("\(rawKey): must be \(op) \(spec.min) and <= \(spec.max).")
                return nil
            }
            return ProfileMutation(label: spec.name) { c in
                let prev = c[keyPath: spec.keyPath]
                c[keyPath: spec.keyPath] = num
                return "\(spec.name): \(prev) -> \(num)"
            }
        }
        if let spec = profileIntSpecs[norm] {
            guard let rawInt = exactInt64(val), rawInt >= Int64(spec.min), rawInt <= Int64(spec.max) else {
                errors.append("\(rawKey): expected integer in \(spec.min)...\(spec.max).")
                return nil
            }
            let next = Int(rawInt)
            return ProfileMutation(label: spec.name) { c in
                let prev = c[keyPath: spec.keyPath]
                c[keyPath: spec.keyPath] = next
                return "\(spec.name): \(prev) -> \(next)"
            }
        }
        if let spec = profileInt64Specs[norm] {
            guard let next = exactInt64(val), next >= spec.min else {
                errors.append("\(rawKey): expected integer >= \(spec.min).")
                return nil
            }
            return ProfileMutation(label: spec.name) { c in
                let prev = c[keyPath: spec.keyPath]
                c[keyPath: spec.keyPath] = next
                return "\(spec.name): \(prev) -> \(next)"
            }
        }
        return nil
    }

    private static func profileListCatalog() -> LCAgentToolExecutionOutcome {
        let lines = LCDeviceModelSpec.all.map { spec in
            "- \(spec.variantId): \(spec.marketingName) [\(spec.groupKind.rawValue)] — \(spec.shortSummary), \(spec.gpuName), minOS \(spec.minOSMajor)"
        }
        return LCAgentToolExecutionOutcome(content: "Hardware catalog (\(LCDeviceModelSpec.all.count) models):\n" + lines.joined(separator: "\n"))
    }

    @MainActor
    private static func profileListPresets() -> LCAgentToolExecutionOutcome {
        let store = LCProfilePresetStore.shared
        var lines: [String] = [
            "Global default policy: \(store.globalDefaultMode.rawValue) (presetId: \(store.globalDefaultPresetId))",
            ""
        ]
        lines.append("Custom presets (\(store.customPresets.count)):")
        if store.customPresets.isEmpty {
            lines.append("  (none)")
        } else {
            for p in store.customPresets {
                lines.append("  - \(p.id) | \(p.name) — \(p.subtitle)")
            }
        }
        lines.append("")
        lines.append("Built-in presets (\(store.builtInPresets.count)):")
        for p in store.builtInPresets {
            lines.append("  - \(p.id) | \(p.name) — \(p.subtitle)")
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }

    @MainActor
    private static func profileRenamePreset(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let query = trimmedArg(args, "preset_id")
        let newName = trimmedArg(args, "preset_name")
        guard !query.isEmpty, !newName.isEmpty else {
            return errorOutcome("rename_preset requires both 'preset_id' and 'preset_name'.")
        }
        guard let preset = matchPreset(query) else {
            return errorOutcome("Preset '\(query)' not found.")
        }
        guard !preset.isBuiltIn else {
            return errorOutcome("Built-in preset '\(preset.name)' cannot be renamed.")
        }
        let oldName = preset.name
        LCProfilePresetStore.shared.renameCustomPreset(id: preset.id, newName: newName)
        return LCAgentToolExecutionOutcome(content: "Renamed preset '\(oldName)' -> '\(newName)' (\(preset.id)).")
    }

    @MainActor
    private static func profileDeletePreset(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("delete_preset is destructive and requires confirm: true.")
        }
        let query = trimmedArg(args, "preset_id")
        guard !query.isEmpty else {
            return errorOutcome("delete_preset requires 'preset_id'.")
        }
        guard let preset = matchPreset(query) else {
            return errorOutcome("Preset '\(query)' not found.")
        }
        guard !preset.isBuiltIn else {
            return errorOutcome("Built-in preset '\(preset.name)' cannot be deleted.")
        }
        LCProfilePresetStore.shared.deleteCustomPreset(id: preset.id)
        return LCAgentToolExecutionOutcome(content: "Deleted custom preset '\(preset.name)' (\(preset.id)).")
    }

    @MainActor
    private static func profileSetDefaultPolicy(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let rawMode = trimmedArg(args, "mode")
        guard let mode = LCGlobalDefaultProfileMode(rawValue: rawMode) else {
            return errorOutcome("Invalid mode '\(rawMode)'. Expected 'off', 'randomCoherentPhone', or 'preset'.")
        }
        let store = LCProfilePresetStore.shared
        let presetQuery = trimmedArg(args, "preset_id")
        if mode == .preset {
            if !presetQuery.isEmpty {
                guard let preset = matchPreset(presetQuery) else {
                    return errorOutcome("Preset '\(presetQuery)' not found.")
                }
                store.globalDefaultPresetId = preset.id
            } else if store.selectedDefaultPreset == nil {
                return errorOutcome("No default preset available; pass 'preset_id'.")
            }
        }
        store.globalDefaultMode = mode
        let detail = mode == .preset ? " (preset: \(store.selectedDefaultPreset?.name ?? store.globalDefaultPresetId))" : ""
        return LCAgentToolExecutionOutcome(content: "Global default container profile policy set to '\(mode.rawValue)'\(detail).")
    }

    @MainActor
    private static func profileApplyDefaultToAll(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("apply_default_to_all is destructive and requires confirm: true.")
        }
        let store = LCProfilePresetStore.shared
        guard store.globalDefaultMode != .off else {
            return errorOutcome("Global default profile policy is 'off'. Set it with set_default_policy first.")
        }

        let model = DataManager.shared.model
        let pool = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
        var updated = 0
        var skippedRunning = 0
        var skippedLocked = 0
        var skippedInaccessible = 0

        for app in pool {
            if !model.isHiddenAppUnlocked && app.appInfo.isLocked {
                skippedLocked += 1
                continue
            }
            guard !app.appInfo.is32bit,
                  let bundleId = app.appInfo.bundleIdentifier(),
                  !bundleId.isEmpty else {
                continue
            }
            var touchedApp = false
            for container in app.uiContainers {
                if MultitaskManager.isUsing(container: container.folderName) ||
                    LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil ||
                    model.activeDebugApp === app {
                    skippedRunning += 1
                    continue
                }
                do {
                    let (_, stopAccess) = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
                    defer { stopAccess() }
                    LCProfilePresetStore.applyConfiguredDefault(to: container)
                    let groupId = container.keychainGroupId >= 0
                        ? container.keychainGroupId
                        : LCContainer.allocateKeychainGroupId(excluding: app.uiContainers)
                    container.makeLCContainerInfoPlist(appIdentifier: bundleId, keychainGroupId: groupId)
                    updated += 1
                    touchedApp = true
                } catch {
                    skippedInaccessible += 1
                }
            }
            if touchedApp {
                app.appInfo.containers = app.uiContainers
                app.appInfo.save()
                app.objectWillChange.send()
            }
        }

        var parts = ["Applied default policy '\(store.globalDefaultMode.rawValue)' to \(updated) container(s)."]
        if skippedRunning > 0 { parts.append("Skipped \(skippedRunning) running container(s).") }
        if skippedLocked > 0 { parts.append("Skipped \(skippedLocked) locked app(s) (unlock first).") }
        if skippedInaccessible > 0 { parts.append("Skipped \(skippedInaccessible) inaccessible external container(s).") }
        return LCAgentToolExecutionOutcome(content: parts.joined(separator: " "))
    }

    @MainActor
    private static func profileExportPresetsJSON() -> LCAgentToolExecutionOutcome {
        let store = LCProfilePresetStore.shared
        guard let data = store.exportCustomPresetsJSON(),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to encode custom presets.")
        }
        let scrubbed = LCAgentKeychain.scrubSecrets(from: text)
        if scrubbed.utf8.count > maxInlinePresetsJSONBytes {
            do {
                let dir = exportsDirectoryURL()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let fileURL = dir.appendingPathComponent("profile-presets-\(Int(Date().timeIntervalSince1970)).json")
                try data.write(to: fileURL, options: .atomic)
                return LCAgentToolExecutionOutcome(
                    content: "Exported \(store.customPresets.count) custom preset(s) to \(fileURL.path) (\(formatBytes(Int64(data.count))); too large to return inline)."
                )
            } catch {
                return errorOutcome("Failed to write presets export: \(error.localizedDescription)")
            }
        }
        return LCAgentToolExecutionOutcome(content: scrubbed)
    }

    @MainActor
    private static func profileImportPresetsJSON(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let raw = trimmedArg(args, "presets_json")
        guard !raw.isEmpty, let data = raw.data(using: .utf8) else {
            return errorOutcome("import_presets_json requires 'presets_json' (JSON array of presets).")
        }
        let replaceExisting = args["replace_existing"]?.boolValue ?? false
        if replaceExisting && args["confirm"]?.boolValue != true {
            return errorOutcome("import_presets_json with replace_existing: true overwrites all existing custom presets and requires confirm: true.")
        }
        do {
            // Validate before deleting existing presets when replacing.
            _ = try JSONDecoder().decode([LCProfilePreset].self, from: data)
            let store = LCProfilePresetStore.shared
            let removedCount: Int
            if replaceExisting {
                let existingIDs = store.customPresets.map(\.id)
                removedCount = existingIDs.count
                for id in existingIDs {
                    store.deleteCustomPreset(id: id)
                }
            } else {
                removedCount = 0
            }
            let imported = try store.importCustomPresetsJSON(data)
            let note = replaceExisting ? " (replaced \(removedCount) existing preset(s))" : ""
            return LCAgentToolExecutionOutcome(content: "Imported \(imported) custom preset(s)\(note). Total custom presets: \(store.customPresets.count).")
        } catch {
            return errorOutcome("Failed to import presets JSON: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func applyCurrentDeviceProfileValues(to container: LCContainer) {
        container.spoofIdentifierForVendor = true
        container.spoofedIdentifier = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        container.spoofDeviceName = UIDevice.current.name
        container.spoofDeviceModel = UIDevice.current.model
        container.spoofSystemName = UIDevice.current.systemName
        container.spoofSystemVersion = UIDevice.current.systemVersion
        container.spoofLocaleIdentifier = Locale.current.identifier
        container.spoofTimeZoneIdentifier = TimeZone.current.identifier
        container.spoofBatteryLevel = 0.85
        container.spoofBatteryState = UIDevice.BatteryState.charging.rawValue
        container.spoofLowPowerModeEnabled = false
        container.spoofSubscriberIdentifier = ""
        container.spoofSubscriberCarrierTokenBase64 = ""
        container.spoofSubscriberSIMInsertedEnabled = false
        container.spoofSubscriberSIMInserted = false
        container.spoofRadioAccessTechnology = ""
        let machine = LCProfileLeakAnalyzer.currentHostMachine()
        container.spoofHardwareModel = machine
        container.spoofDeviceVariantId = LCDeviceModelSpec.find(hwMachine: machine)?.variantId ?? ""
        container.spoofHostName = currentSysctlString("kern.hostname")
        container.spoofBoardModel = currentSysctlString("hw.model")
        container.spoofKernelVersion = currentSysctlString("kern.version")
        container.spoofBootTime = Int64(Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime)
        container.spoofCPUType = Int(currentSysctlInt64("hw.cputype"))
        container.spoofCPUSubtype = Int(currentSysctlInt64("hw.cpusubtype"))
        container.spoofProcessorCount = ProcessInfo.processInfo.processorCount
        container.spoofPhysicalMemory = Int64(ProcessInfo.processInfo.physicalMemory)
        container.spoofThermalState = ProcessInfo.processInfo.thermalState.rawValue
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let screen = scene.screen
            container.spoofScreenWidth = screen.nativeBounds.width
            container.spoofScreenHeight = screen.nativeBounds.height
            container.spoofScreenScale = screen.scale
            container.spoofScreenNativeScale = screen.nativeScale
            container.spoofMaximumFramesPerSecond = screen.maximumFramesPerSecond
            container.spoofScreenBrightness = screen.brightness
            let traits = scene.traitCollection
            container.spoofUserInterfaceStyle = traits.userInterfaceStyle.rawValue
            container.spoofAccessibilityContrast = traits.accessibilityContrast.rawValue
            container.spoofDisplayGamut = traits.displayGamut.rawValue
            container.spoofHorizontalSizeClass = traits.horizontalSizeClass.rawValue
            container.spoofVerticalSizeClass = traits.verticalSizeClass.rawValue
            container.spoofPreferredContentSizeCategory = traits.preferredContentSizeCategory.rawValue
            if let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first {
                container.spoofSafeAreaTop = window.safeAreaInsets.top
                container.spoofSafeAreaLeft = window.safeAreaInsets.left
                container.spoofSafeAreaBottom = window.safeAreaInsets.bottom
                container.spoofSafeAreaRight = window.safeAreaInsets.right
            }
        }
        if let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]) {
            container.spoofStorageTotalCapacity = Int64(values.volumeTotalCapacity ?? Int(container.spoofStorageTotalCapacity))
            container.spoofStorageAvailableCapacity = Int64(values.volumeAvailableCapacity ?? Int(container.spoofStorageAvailableCapacity))
        }
        if let gpu = MTLCreateSystemDefaultDevice() {
            container.spoofGPUName = gpu.name
            container.spoofGPUWorkingSetSize = Int64(clamping: gpu.recommendedMaxWorkingSetSize)
        }
        let audio = AVAudioSession.sharedInstance()
        container.spoofAudioOutputVolume = Double(audio.outputVolume)
        container.spoofAudioSampleRate = audio.sampleRate
        container.spoofAudioOutputLatency = audio.outputLatency
        container.spoofAudioInputLatency = audio.inputLatency
        container.spoofAudioOtherPlaying = audio.isOtherAudioPlaying
        container.spoofAudioOutputChannels = audio.outputNumberOfChannels
        container.spoofAudioInputChannels = audio.inputNumberOfChannels
    }

    private static func currentSysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var value = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return "" }
        return String(decoding: value.prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    private static func currentSysctlInt64(_ name: String) -> Int64 {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        if sysctlbyname(name, &value, &size, nil, 0) == 0 { return value }
        var value32: Int32 = 0
        size = MemoryLayout<Int32>.size
        if sysctlbyname(name, &value32, &size, nil, 0) == 0 { return Int64(value32) }
        return 0
    }

    @MainActor
    private static func persistContainerProfile(app: LCAppModel, container: LCContainer) throws {
        guard let bundleId = app.appInfo.bundleIdentifier(), !bundleId.isEmpty else {
            throw "App bundle identifier is missing."
        }
        let groupId = container.keychainGroupId >= 0
            ? container.keychainGroupId
            : LCContainer.allocateKeychainGroupId(excluding: app.uiContainers)
        container.makeLCContainerInfoPlist(appIdentifier: bundleId, keychainGroupId: groupId)
        app.appInfo.containers = app.uiContainers
        app.appInfo.save()
        app.objectWillChange.send()
    }

    @MainActor
    private static func formatAuditReport(_ report: LCProfileAuditReport, container: LCContainer) -> String {
        var lines = [
            "Audit for '\(container.name)' [\(container.folderName)]: \(report.status.title)",
            "- realHostMachine: \(report.realHostMachine)",
            "- matchedSpec: \(report.matchedSpec.map { "\($0.marketingName) (\($0.variantId))" } ?? "none")",
            "- hasAutoFixableIssues: \(report.hasAutoFixableIssues)"
        ]
        if let t = report.telemetry {
            lines.append("- telemetry interceptions: hw=\(t.hardwareInterceptions), net=\(t.networkInterceptions), webkit=\(t.webkitInterceptions)")
        }
        if report.findings.isEmpty {
            lines.append("Findings: none.")
        } else {
            lines.append("Findings (\(report.findings.count)):")
            for f in report.findings.sorted(by: { $0.severity > $1.severity }) {
                let fix = f.isAutoFixable ? " [auto-fixable]" : ""
                lines.append("  - [\(f.severity.badgeText)] (\(f.vector.rawValue)) \(f.title)\(fix): \(f.detail)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func matchHardwareSpec(_ query: String) -> LCDeviceModelSpec? {
        let all = LCDeviceModelSpec.all
        if let hit = all.first(where: { $0.variantId.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        if let hit = all.first(where: { $0.hwMachine.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        if let hit = all.first(where: { $0.marketingName.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        return all.first {
            $0.marketingName.localizedCaseInsensitiveContains(query) ||
            $0.variantId.localizedCaseInsensitiveContains(query) ||
            $0.hwMachine.localizedCaseInsensitiveContains(query)
        }
    }

    @MainActor
    private static func matchPreset(_ query: String) -> LCProfilePreset? {
        let all = LCProfilePresetStore.shared.allPresets
        if let hit = all.first(where: { $0.id.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        if let hit = all.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        return all.first {
            $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
        }
    }

    // MARK: - 3. app_query_sqlite

    @MainActor
    private static func executeAppQuerySQLite(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let relativePath = trimmedArg(args, "path")
        let scopeRaw = trimmedArg(args, "scope").lowercased()
        let scope = scopeRaw.isEmpty ? "data" : scopeRaw
        guard scope == "data" || scope == "bundle" else {
            return errorOutcome("Invalid scope '\(scope)'. Expected 'data' or 'bundle'.")
        }
        guard !relativePath.isEmpty else {
            return errorOutcome("app_query_sqlite requires 'path' relative to the selected \(scope) root.")
        }

        let model = DataManager.shared.model
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        let rootURL: URL
        var stopAccess: (() -> Void)?
        if scope == "bundle" {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                return errorOutcome("Unable to locate app bundle path.")
            }
            rootURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
        } else {
            guard let container = resolveContainer(args: args, on: app) else {
                return containerNotFoundOutcome(app: app, query: trimmedArg(args, "container_folder_name"))
            }
            do {
                let (url, release) = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
                rootURL = url
                stopAccess = release
            } catch {
                return errorOutcome("Unable to access container '\(container.name)': \(error.localizedDescription)")
            }
        }
        defer { stopAccess?() }

        let table = trimmedArg(args, "table")
        let sql = args["sql"]?.stringValue ?? ""
        let limit = max(1, min(args["limit"]?.intValue ?? defaultSQLiteRows, maxSQLiteRows))
        let offset = max(0, args["offset"]?.intValue ?? 0)

        do {
            let output = try await lcRunOffMain {
                let dbURL = try Self.resolveSafeRelativePath(rootURL: rootURL, relativePath: relativePath)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: dbURL.path, isDirectory: &isDir), !isDir.boolValue else {
                    throw "Database file not found at '\(relativePath)'."
                }
                switch action {
                case "tables":
                    return try Self.sqliteListTables(dbURL: dbURL, rootURL: rootURL, relativePath: relativePath)
                case "rows":
                    guard !table.isEmpty else {
                        throw "rows action requires 'table'."
                    }
                    return try Self.sqliteReadRows(dbURL: dbURL, table: table, limit: limit, offset: offset)
                case "query":
                    guard !sql.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw "query action requires non-empty 'sql'."
                    }
                    return try Self.sqliteRunQuery(dbURL: dbURL, sql: sql, limit: limit)
                default:
                    throw "Unknown app_query_sqlite action '\(action)'."
                }
            }
            return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: output))
        } catch {
            return errorOutcome(error.localizedDescription)
        }
    }

    private static func sqliteListTables(dbURL: URL, rootURL: URL, relativePath: String) throws -> String {
        let tables = try LCFileExplorerService.loadSQLiteTables(at: dbURL, rootURL: rootURL, needsSecurityScope: false)
        var result = "Tables/views in \(relativePath) (\(tables.count)):\n"
        var truncated = false
        for item in tables {
            let countLabel = item.rowCount >= 0 ? "\(item.rowCount) rows" : "row count unavailable"
            let schema = item.createSQL.count > 2048 ? String(item.createSQL.prefix(2048)) + "…" : item.createSQL
            let entry = "- \(item.name) (\(countLabel))\n  \(schema.isEmpty ? "(no SQL)" : schema)\n"
            if result.utf8.count + entry.utf8.count > maxSQLiteOutputBytes {
                truncated = true
                break
            }
            result.append(entry)
        }
        if truncated {
            result.append("... [truncated at \(maxSQLiteOutputBytes / 1024) KB limit]\n")
        }
        return result
    }

    private static func sqliteReadRows(dbURL: URL, table: String, limit: Int, offset: Int) throws -> String {
        let db = try LCFileExplorerService.openSQLiteReadOnly(at: dbURL)
        defer { sqlite3_close(db) }

        let quoted = try LCFileExplorerService.quoteSQLiteIdentifier(table)
        var totalRows: Int64?
        var countStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM \(quoted);", -1, &countStmt, nil) == SQLITE_OK, let countStmt {
            defer { sqlite3_finalize(countStmt) }
            if sqlite3_stmt_readonly(countStmt) != 0, sqlite3_step(countStmt) == SQLITE_ROW {
                totalRows = sqlite3_column_int64(countStmt, 0)
            }
        }
        let sql = "SELECT * FROM \(quoted) LIMIT \(limit) OFFSET \(offset);"
        return try sqliteExecutePreparedReadOnly(db: db, sql: sql, limit: limit, headerPrefix: "Table \(table) (offset=\(offset), limit=\(limit)\(totalRows.map { ", total=\($0)" } ?? ""))")
    }

    private static func sqliteRunQuery(dbURL: URL, sql: String, limit: Int) throws -> String {
        if isDisallowedReadOnlySQL(sql) {
            throw "Only read-only SQL statements are allowed."
        }
        let db = try LCFileExplorerService.openSQLiteReadOnly(at: dbURL)
        defer { sqlite3_close(db) }
        return try sqliteExecutePreparedReadOnly(db: db, sql: sql, limit: limit, headerPrefix: "Query result (limit=\(limit))")
    }

    private static func sqliteExecutePreparedReadOnly(
        db: OpaquePointer,
        sql: String,
        limit: Int,
        headerPrefix: String
    ) throws -> String {
        let prepared: OpaquePointer = try sql.withCString { cSql in
            var stmt: OpaquePointer?
            var tail: UnsafePointer<CChar>?
            let rc = sqlite3_prepare_v2(db, cSql, -1, &stmt, &tail)
            guard rc == SQLITE_OK else {
                if let stmt { sqlite3_finalize(stmt) }
                throw LCFileExplorerError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
            }
            if let tail {
                var ptr = tail
                while ptr.pointee != 0 {
                    let byte = UInt8(bitPattern: ptr.pointee)
                    if byte != UInt8(ascii: " ") && byte != UInt8(ascii: "\t") &&
                        byte != UInt8(ascii: "\n") && byte != UInt8(ascii: "\r") &&
                        byte != UInt8(ascii: ";") {
                        if let stmt { sqlite3_finalize(stmt) }
                        throw "Only a single SQL statement is allowed."
                    }
                    ptr = ptr.advanced(by: 1)
                }
            }
            guard let stmt else {
                throw "SQL query is empty."
            }
            return stmt
        }
        defer { sqlite3_finalize(prepared) }

        guard sqlite3_stmt_readonly(prepared) != 0 else {
            throw "Only read-only SQL statements are allowed."
        }

        let colCount = Int(sqlite3_column_count(prepared))
        var columns: [String] = []
        columns.reserveCapacity(colCount)
        for idx in 0..<colCount {
            let name = sqlite3_column_name(prepared, Int32(idx)).map { String(cString: $0) } ?? "col_\(idx)"
            columns.append(name)
        }

        var rowLines: [String] = []
        var usedBytes = headerPrefix.utf8.count + 256
        var hasMoreRows = false
        var truncatedByBytes = false

        while true {
            if Task.isCancelled {
                throw CancellationError()
            }
            let stepRC = sqlite3_step(prepared)
            if stepRC == SQLITE_DONE {
                break
            }
            guard stepRC == SQLITE_ROW else {
                throw LCFileExplorerError.sqliteFailed(String(cString: sqlite3_errmsg(db)))
            }
            if rowLines.count >= limit {
                hasMoreRows = true
                break
            }
            var rowValues: [Any] = []
            rowValues.reserveCapacity(colCount)
            for idx in 0..<colCount {
                rowValues.append(readSQLiteCell(stmt: prepared, index: Int32(idx)))
            }
            let encodedLine: String
            if let lineData = try? JSONSerialization.data(withJSONObject: rowValues, options: []),
               let lineStr = String(data: lineData, encoding: .utf8) {
                encodedLine = lineStr
            } else {
                encodedLine = String(describing: rowValues)
            }
            if usedBytes + encodedLine.utf8.count + 1 > maxSQLiteOutputBytes {
                truncatedByBytes = true
                hasMoreRows = true
                break
            }
            rowLines.append(encodedLine)
            usedBytes += encodedLine.utf8.count + 1
        }

        let colsLine: String
        if let colData = try? JSONSerialization.data(withJSONObject: columns, options: []),
           let colStr = String(data: colData, encoding: .utf8) {
            colsLine = colStr
        } else {
            colsLine = String(describing: columns)
        }

        var out = "\(headerPrefix), returned=\(rowLines.count), has_more=\(hasMoreRows)\ncolumns: \(colsLine)\n"
        for line in rowLines {
            out.append(line)
            out.append("\n")
        }
        if truncatedByBytes {
            out.append("... [truncated at \(maxSQLiteOutputBytes / 1024) KB output limit]\n")
        }
        return out
    }

    private static func readSQLiteCell(stmt: OpaquePointer, index: Int32) -> Any {
        switch sqlite3_column_type(stmt, index) {
        case SQLITE_NULL:
            return NSNull()
        case SQLITE_INTEGER:
            return sqlite3_column_int64(stmt, index)
        case SQLITE_FLOAT:
            let val = sqlite3_column_double(stmt, index)
            return val.isFinite ? val : String(val)
        case SQLITE_TEXT:
            guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
            let byteCount = Int(sqlite3_column_bytes(stmt, index))
            guard byteCount > 0 else { return "" }
            let readLen = min(byteCount, maxSQLiteCellChars * 4 + 4)
            let decoded = String(decoding: Data(bytes: ptr, count: readLen), as: UTF8.self)
            if decoded.count > maxSQLiteCellChars || byteCount > readLen {
                return String(decoded.prefix(maxSQLiteCellChars)) + "… [truncated, \(byteCount) bytes]"
            }
            return decoded
        case SQLITE_BLOB:
            let byteCount = Int(sqlite3_column_bytes(stmt, index))
            guard byteCount > 0, let ptr = sqlite3_column_blob(stmt, index) else {
                return "<BLOB 0 bytes>"
            }
            let prefixLen = min(byteCount, maxSQLiteBlobHexBytes)
            let bytes = UnsafeRawBufferPointer(start: ptr, count: prefixLen)
            let hex = bytes.map { String(format: "%02x", $0) }.joined()
            let suffix = byteCount > prefixLen ? "…" : ""
            return "<BLOB \(byteCount) bytes: \(hex)\(suffix)>"
        default:
            return ""
        }
    }

    private static let readOnlyPragmasNoArgs: Set<String> = [
        "table_list", "database_list", "user_version", "schema_version",
        "encoding", "journal_mode", "page_count", "page_size",
        "compile_options", "collation_list", "function_list", "module_list",
        "integrity_check", "quick_check", "query_only"
    ]

    private static let readOnlyPragmasWithArg: Set<String> = [
        "table_info", "table_xinfo", "table_list",
        "index_list", "index_info", "index_xinfo", "foreign_key_list"
    ]

    private static let allowedReadOnlyLeadingKeywords: Set<String> = [
        "select", "with", "values", "explain", "pragma"
    ]

    private static func isDisallowedReadOnlySQL(_ sql: String) -> Bool {
        var idx = sql.startIndex
        while idx < sql.endIndex {
            let ch = sql[idx]
            if ch.isWhitespace {
                idx = sql.index(after: idx)
            } else if sql[idx...].hasPrefix("--") {
                if let nl = sql[idx...].firstIndex(of: "\n") {
                    idx = sql.index(after: nl)
                } else {
                    return false
                }
            } else if sql[idx...].hasPrefix("/*") {
                let afterStart = sql.index(idx, offsetBy: 2)
                if let end = sql[afterStart...].range(of: "*/") {
                    idx = end.upperBound
                } else {
                    return false
                }
            } else {
                break
            }
        }
        let remainder = sql[idx...].lowercased()
        guard !remainder.isEmpty else { return false }
        let keyword = String(remainder.prefix(while: { $0.isLetter || $0 == "_" }))
        guard allowedReadOnlyLeadingKeywords.contains(keyword) else { return true }
        guard keyword == "pragma" else { return false }
        let afterPragma = remainder.dropFirst(6).drop(while: { $0.isWhitespace })
        if afterPragma.contains("=") { return true }
        let nameToken = afterPragma.prefix(while: { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
        let pragmaName = String(nameToken.split(separator: ".").last ?? "")
        let trailing = afterPragma.dropFirst(nameToken.count).drop(while: { $0.isWhitespace })
        if trailing.hasPrefix("(") {
            return !readOnlyPragmasWithArg.contains(pragmaName)
        }
        return !readOnlyPragmasNoArgs.contains(pragmaName) && !readOnlyPragmasWithArg.contains(pragmaName)
    }

    // MARK: - 4. livecontainer_settings

    private enum DefaultsSuite: Sendable {
        case standard
        case appGroup

        var defaults: UserDefaults {
            switch self {
            case .standard: return UserDefaults.standard
            case .appGroup: return LCUtils.appGroupUserDefault
            }
        }

        var label: String {
            switch self {
            case .standard: return "standard"
            case .appGroup: return "appGroup"
            }
        }
    }

    private enum SettingValueKind: Sendable {
        case bool(defaultValue: Bool)
        case string(defaultValue: String)
        case double(defaultValue: Double, min: Double, max: Double)
        case multitaskMode
        case jitEnabler
    }

    private struct SettingDescriptor: Sendable {
        let key: String
        let suite: DefaultsSuite
        let category: String
        let kind: SettingValueKind
    }

    private enum ParsedSettingValue: Sendable {
        case bool(Bool)
        case string(String)
        case double(Double)
        case int(Int)
    }

    private static let allowedSettings: [SettingDescriptor] = [
        // Global (UserDefaults.standard)
        .init(key: "LCFrameShortcutIcons", suite: .standard, category: "global", kind: .bool(defaultValue: false)),
        .init(key: "LCSwitchAppWithoutAsking", suite: .standard, category: "global", kind: .bool(defaultValue: false)),
        .init(key: "LCOpenWebPageWithoutAsking", suite: .standard, category: "global", kind: .bool(defaultValue: false)),
        .init(key: "LCMultiAllowGameCategory", suite: .standard, category: "multi_lc", kind: .bool(defaultValue: false)),
        .init(key: "LCMultiAllowGameMode", suite: .standard, category: "multi_lc", kind: .bool(defaultValue: false)),

        // Global / JIT (LCUtils.appGroupUserDefault)
        .init(key: "LCDontSignApp", suite: .appGroup, category: "global", kind: .bool(defaultValue: false)),
        .init(key: "LCEditBeforeInstall", suite: .appGroup, category: "global", kind: .bool(defaultValue: false)),
        .init(key: "LCStrictHiding", suite: .appGroup, category: "global", kind: .bool(defaultValue: false)),
        .init(key: "dynamicColors", suite: .appGroup, category: "global", kind: .bool(defaultValue: true)),
        .init(key: "darkModeIcon", suite: .appGroup, category: "global", kind: .bool(defaultValue: false)),
        .init(key: "LCSelected32BitEmulator", suite: .appGroup, category: "global", kind: .string(defaultValue: "")),
        .init(key: "LCSideJITServerAddress", suite: .appGroup, category: "jit", kind: .string(defaultValue: "")),
        .init(key: "LCDeviceUDID", suite: .appGroup, category: "jit", kind: .string(defaultValue: "")),
        .init(key: "LCJITEnablerType", suite: .appGroup, category: "jit", kind: .jitEnabler),

        // Multitask (exact suites from LCMultitaskSettingView.swift)
        .init(key: "LCLaunchInMultitaskMode", suite: .standard, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCLaunchMultitaskMaximized", suite: .standard, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCMultitaskMode", suite: .appGroup, category: "multitask", kind: .multitaskMode),
        .init(key: "LCMultitaskBottomWindowBar", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCAutoEndPiP", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCSkipTerminatedScreen", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCRestartTerminatedApp", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCMaxOneAppOnStage", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCDockWidth", suite: .appGroup, category: "multitask", kind: .double(defaultValue: 80, min: 20, max: 120)),
        .init(key: "LCHideCollapsedDock", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCAutoHideMultitaskDock", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCAutoHideMultitaskDockDelay", suite: .appGroup, category: "multitask", kind: .double(defaultValue: 3, min: 1, max: 10)),
        .init(key: "LCRedirectURLToHost", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCMultitaskEmulateSpoofViewport", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
        .init(key: "LCKeepMinimizedAppsActive", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),

        // Developer (UserDefaults.standard)
        .init(key: "LCLoadModulesToSelf", suite: .standard, category: "dev", kind: .bool(defaultValue: false)),
        .init(key: "LCIgnoreJITOnLaunch", suite: .standard, category: "dev", kind: .bool(defaultValue: false)),
        .init(key: "LCKeepSelectedWhenQuit", suite: .standard, category: "dev", kind: .bool(defaultValue: false)),
        .init(key: "LCWaitForDebugger", suite: .standard, category: "dev", kind: .bool(defaultValue: false)),
        .init(key: "LCSharePrivateDataWithLiveProcess", suite: .standard, category: "dev", kind: .bool(defaultValue: false)),
        .init(key: "BKNoWatchdogs", suite: .standard, category: "dev", kind: .bool(defaultValue: false))
    ]

    @MainActor
    private static func executeLiveContainerSettings(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        switch action {
        case "get":
            return settingsGet(args: args)
        case "set":
            return await settingsSet(args: args)
        case "sort_get":
            return settingsSortGet()
        case "sort_set":
            return settingsSortSet(args: args)
        case "multi_lc_priority":
            return settingsMultiLCPriority(args: args)
        case "multi_lc_build_ipa":
            return await settingsMultiLCBuildIPA(args: args, progressHandler: progressHandler)
        case "import_certificate":
            return await settingsImportCertificate(args: args)
        case "import_builtin_sidestore_cert":
            return settingsImportBuiltInSideStoreCert()
        case "remove_certificate":
            return settingsRemoveCertificate(args: args)
        case "nuke_sidestore":
            return await settingsNukeSideStore(args: args)
        case "export_dyld":
            return await settingsExportDyld()
        case "export_main_bundle":
            return await settingsExportMainBundle(progressHandler: progressHandler)
        case "clear_notifications":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("clear_notifications requires confirm: true.")
            }
            let center = UNUserNotificationCenter.current()
            center.removeAllDeliveredNotifications()
            center.removeAllPendingNotificationRequests()
            try? await center.setBadgeCount(0)
            return LCAgentToolExecutionOutcome(content: "Cleared all pending and delivered notifications and reset badge count to 0.")
        case "reset_symbol_offsets":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("reset_symbol_offsets requires confirm: true.")
            }
            LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
            return LCAgentToolExecutionOutcome(content: "Removed 'symbolOffsetCache' from App Group UserDefaults.")
        case "move_app_group":
            return await settingsMoveAppGroup(args: args)
        case "move_dangling_folders":
            return await settingsMoveDanglingFolders(args: args)
        case "wipe_guest_keychain":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("wipe_guest_keychain is destructive and requires confirm: true.")
            }
            do {
                try await LCDataManagementView.wipeGuestKeychain()
                return LCAgentToolExecutionOutcome(content: "Wiped all guest app keychain access groups (host keychain, signing certificate, and agent API keys are untouched).")
            } catch {
                return errorOutcome("Failed to wipe guest keychain: \(error.localizedDescription)")
            }
        default:
            return errorOutcome("Unknown livecontainer_settings action '\(action)'.")
        }
    }

    @MainActor
    private static func settingsGet(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        let filter = trimmedArg(args, "key").lowercased()
        let hasCert = LCUtils.certificateData() != nil && LCSharedUtils.certificatePassword() != nil
        var lines = [
            "developer_mode (in-memory, mutable): \(model.developerMode)",
            "multiLCStatus: \(model.multiLCStatus)",
            "has_signing_certificate: \(hasCert)"
        ]
        for desc in allowedSettings {
            if !filter.isEmpty && desc.key.lowercased() != filter && desc.category.lowercased() != filter {
                continue
            }
            if desc.key == "LCStrictHiding" && !model.isHiddenAppUnlocked {
                lines.append("- [\(desc.category) / \(desc.suite.label)] \(desc.key) = [locked]")
                continue
            }
            lines.append("- [\(desc.category) / \(desc.suite.label)] \(desc.key) = \(readSettingDisplayValue(desc))")
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")))
    }

    @MainActor
    private static func settingsSet(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        var pairs: [(key: String, rawValue: String)] = []
        if let batch = args["settings"]?.arrayValue, !batch.isEmpty {
            for item in batch {
                guard let obj = item.objectValue,
                      let k = obj["key"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !k.isEmpty,
                      let v = obj["value"].flatMap(coerceStringValue) else {
                    return errorOutcome("Each entry in 'settings' must be {key: string, value: string}.")
                }
                pairs.append((k, v))
            }
        } else {
            let k = trimmedArg(args, "key")
            guard !k.isEmpty, let v = args["value"].flatMap(coerceStringValue) else {
                return errorOutcome("set requires either ('key' and 'value') or a non-empty 'settings' array.")
            }
            pairs.append((k, v))
        }

        let byLower = Dictionary(uniqueKeysWithValues: allowedSettings.map { ($0.key.lowercased(), $0) })
        var resolved: [(SettingDescriptor, String)] = []
        var pendingDeveloperMode: Bool? = nil
        var needsAuth = false
        var errors: [String] = []
        for (rawKey, rawVal) in pairs {
            let norm = canonicalKey(rawKey)
            if norm == "developermode" {
                let trimmed = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
                if let parsed = parseBoolString(trimmed) {
                    pendingDeveloperMode = parsed
                } else {
                    errors.append("developer_mode: expected boolean ('true'/'false').")
                }
                continue
            }
            guard let desc = byLower[rawKey.lowercased()] else {
                let allowedList = (["developer_mode"] + allowedSettings.map(\.key)).joined(separator: ", ")
                return errorOutcome("Setting '\(rawKey)' is not in the allowlist. Allowed keys: \(allowedList)")
            }
            if desc.key == "LCStrictHiding" {
                needsAuth = true
            }
            resolved.append((desc, rawVal))
        }

        var pendingWrites: [(SettingDescriptor, ParsedSettingValue)] = []
        for (desc, rawVal) in resolved {
            let trimmed = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)
            switch desc.kind {
            case .bool:
                if let parsed = parseBoolString(trimmed) {
                    pendingWrites.append((desc, .bool(parsed)))
                } else {
                    errors.append("\(desc.key): expected boolean ('true'/'false').")
                }
            case .string:
                pendingWrites.append((desc, .string(trimmed)))
            case .double(_, let minVal, let maxVal):
                if let parsed = Double(trimmed), parsed.isFinite, parsed >= minVal, parsed <= maxVal {
                    pendingWrites.append((desc, .double(parsed)))
                } else {
                    errors.append("\(desc.key): expected number in \(minVal)...\(maxVal).")
                }
            case .multitaskMode:
                if let parsed = parseMultitaskMode(trimmed) {
                    pendingWrites.append((desc, .int(parsed.rawValue)))
                } else {
                    errors.append("\(desc.key): expected 'virtualWindow' (0) or 'nativeWindow' (1).")
                }
            case .jitEnabler:
                if let parsed = parseJITEnabler(trimmed) {
                    pendingWrites.append((desc, .int(parsed.rawValue)))
                } else {
                    errors.append("\(desc.key): expected 0...7 or JITEnablerType name (BuiltIn, SideJITServer, StikJIT, JITStreamerEBLegacy, StikJITLC, SideStore, StosDebug, StosDebugLC).")
                }
            }
        }
        if !errors.isEmpty {
            return errorOutcome("Settings update rejected (no changes applied):\n" + errors.map { "- \($0)" }.joined(separator: "\n"))
        }

        let model = DataManager.shared.model
        if needsAuth, let authError = await ensureAuthenticated(in: model) {
            return authError
        }

        var changes: [String] = []
        if let nextDevMode = pendingDeveloperMode {
            let before = model.developerMode
            model.developerMode = nextDevMode
            changes.append("developer_mode [in-memory]: \(before) -> \(nextDevMode)")
        }
        var touchedStrictHiding = false
        for (desc, parsedValue) in pendingWrites {
            let before = readSettingDisplayValue(desc)
            let defaults = desc.suite.defaults
            switch parsedValue {
            case .bool(let b): defaults.set(b, forKey: desc.key)
            case .string(let s): defaults.set(s, forKey: desc.key)
            case .double(let d): defaults.set(d, forKey: desc.key)
            case .int(let i): defaults.set(i, forKey: desc.key)
            }
            if desc.key == "LCStrictHiding" {
                touchedStrictHiding = true
            }
            let after = readSettingDisplayValue(desc)
            changes.append("\(desc.key) [\(desc.suite.label)]: \(before) -> \(after)")
        }

        if touchedStrictHiding {
            LCLaunchCatalogSync.syncFromSharedModel()
        }
        return LCAgentToolExecutionOutcome(
            content: LCAgentKeychain.scrubSecrets(from: "Updated settings:\n" + changes.map { "- \($0)" }.joined(separator: "\n"))
        )
    }

    @MainActor
    private static func settingsSortGet() -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        let sortManager = LCAppSortManager.shared
        let hiddenIDs: Set<String> = model.isHiddenAppUnlocked
            ? []
            : Set(model.hiddenApps.compactMap { sortManager.getUniqueIdentifier(for: $0) })
        let visibleOrder = sortManager.customSortOrder.filter { !hiddenIDs.contains($0) }
        var lines = [
            "sort_type: \(sortManager.appSortType.rawValue)",
            "custom_order (\(visibleOrder.count)):"
        ]
        if visibleOrder.isEmpty {
            lines.append("  (empty)")
        } else {
            for entry in visibleOrder {
                lines.append("  - \(entry)")
            }
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }

    @MainActor
    private static func settingsSortSet(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let sortManager = LCAppSortManager.shared
        let rawType = trimmedArg(args, "sort_type")
        let hasOrder = args["custom_order"]?.arrayValue != nil
        guard !rawType.isEmpty || hasOrder else {
            return errorOutcome("sort_set requires 'sort_type' and/or 'custom_order'.")
        }

        var changes: [String] = []
        if !rawType.isEmpty {
            guard let parsed = AppSortType.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(rawType) == .orderedSame }) else {
                let valid = AppSortType.allCases.map(\.rawValue).joined(separator: ", ")
                return errorOutcome("Invalid sort_type '\(rawType)'. Allowed: \(valid).")
            }
            let prev = sortManager.appSortType.rawValue
            sortManager.appSortType = parsed
            changes.append("sort_type: \(prev) -> \(parsed.rawValue)")
        }
        if let orderValues = args["custom_order"]?.arrayValue {
            var entries = orderValues
                .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let model = DataManager.shared.model
            if !model.isHiddenAppUnlocked {
                let hiddenIDs = Set(model.hiddenApps.compactMap { sortManager.getUniqueIdentifier(for: $0) })
                let existingHidden = sortManager.customSortOrder.filter { hiddenIDs.contains($0) && !entries.contains($0) }
                entries.append(contentsOf: existingHidden)
            }
            sortManager.customSortOrder = entries
            changes.append("custom_order: updated")
        }
        sortManager.refreshSort()
        return LCAgentToolExecutionOutcome(content: "Updated app sort: " + changes.joined(separator: "; "))
    }

    @MainActor
    private static func settingsMultiLCPriority(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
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
    private static func settingsMultiLCBuildIPA(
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
    private static func settingsImportCertificate(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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
    private static func settingsImportBuiltInSideStoreCert() -> LCAgentToolExecutionOutcome {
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
    private static func settingsRemoveCertificate(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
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
    private static func settingsNukeSideStore(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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
    private static func settingsExportDyld() async -> LCAgentToolExecutionOutcome {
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
    private static func settingsExportMainBundle(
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
    private static func settingsMoveAppGroup(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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
    private static func settingsMoveDanglingFolders(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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

    private static func readSettingDisplayValue(_ desc: SettingDescriptor) -> String {
        let d = desc.suite.defaults
        switch desc.kind {
        case .bool(let def):
            let val = d.object(forKey: desc.key) == nil ? def : d.bool(forKey: desc.key)
            return val ? "true" : "false"
        case .string(let def):
            return d.string(forKey: desc.key) ?? def
        case .double(let def, _, _):
            let val = d.object(forKey: desc.key) == nil ? def : d.double(forKey: desc.key)
            return String(val)
        case .multitaskMode:
            let mode = MultitaskMode(rawValue: d.integer(forKey: desc.key)) ?? .virtualWindow
            return mode == .nativeWindow ? "nativeWindow (1)" : "virtualWindow (0)"
        case .jitEnabler:
            let enabler = JITEnablerType.resolved(from: d)
            return "\(enabler.displayName) (\(enabler.rawValue))"
        }
    }

    private static func parseMultitaskMode(_ raw: String) -> MultitaskMode? {
        switch raw.lowercased() {
        case "0", "virtual", "virtualwindow", "virtual_window": return .virtualWindow
        case "1", "native", "nativewindow", "native_window": return .nativeWindow
        default: return nil
        }
    }

    private static func parseJITEnabler(_ raw: String) -> JITEnablerType? {
        if let n = Int(raw) {
            return JITEnablerType(rawValue: n)
        }
        switch canonicalKey(raw) {
        case "builtin", "builtinjit", "standalone": return .builtIn
        case "sidejitserver": return .SideJITServer
        case "stikjit", "stikdebug": return .StikJIT
        case "jitstreamereblegacy", "jitstreamereb": return .JITStreamerEBLegacy
        case "stikjitlc", "stikdebuglc": return .StikJITLC
        case "sidestore": return .SideStore
        case "stosdebug": return .StosDebug
        case "stosdebuglc": return .StosDebugLC
        default: return nil
        }
    }

    // MARK: - 5. Built-In Standalone JIT Tools

    @MainActor
    private static func executeJITStatus(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let jit = LCBuiltInJITService.shared
        let signer = LCSelfSignerManager.shared
        let enabler = JITEnablerType.resolved(from: LCUtils.appGroupUserDefault)
        let txmRequired = LCBuiltInJITScriptEngine.isTXMRequired

        let stateDescription: String
        switch jit.state {
        case .idle:
            stateDescription = "idle"
        case .connecting(let msg):
            stateDescription = "connecting (\(msg))"
        case .attaching(let msg):
            stateDescription = "attaching (\(msg))"
        case .active(let pid, let bundleID, let appName, let mode):
            stateDescription = "active (app=\(appName), bundle_id=\(bundleID), pid=\(pid), mode=\(mode))"
        case .failed(let reason):
            stateDescription = "failed (\(reason))"
        }

        let requestedTail = Int(exactInt64(args["tail"] ?? .int(20)) ?? 20)
        let tailCount = max(0, min(100, requestedTail))
        let recentLogs = tailCount > 0 ? Array(jit.logs.suffix(tailCount)) : []

        var lines: [String] = [
            "Built-In JIT Status:",
            "- state: \(stateDescription)",
            "- is_busy: \(jit.isBusy)",
            "- configured_enabler: \(enabler.displayName) (\(enabler.rawValue))",
            "- txm_required: \(txmRequired)",
            "- pairing_ready: \(signer.pairingStatus.isPaired) (record=\(signer.pairingStatus.recordKind.rawValue))",
            "- loopback_active: \(signer.pairingStatus.loopbackActive) (backend=\(signer.pairingStatus.loopbackBackend.rawValue))",
            "- cached_external_apps: \(jit.installedExternalApps.count)"
        ]
        if let err = jit.lastError, !err.isEmpty {
            lines.append("- last_error: \(err)")
        }
        if !recentLogs.isEmpty {
            lines.append("- recent_logs (\(recentLogs.count)):")
            for entry in recentLogs {
                lines.append("  \(entry)")
            }
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }

    @MainActor
    private static func executeJITListExternalApps(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let jit = LCBuiltInJITService.shared
        let cachedOnly = args["cached_only"]?.boolValue ?? false
        let includeSystem = args["include_system"]?.boolValue ?? false
        let query = trimmedArg(args, "query")

        if !cachedOnly {
            progressHandler?("Listing External Apps", "Querying installed apps over RemotePairing…")
            await jit.refreshInstalledExternalApps()
            if jit.installedExternalApps.isEmpty, let err = jit.lastError, !err.isEmpty {
                return errorOutcome("Failed to list external apps: \(err)")
            }
        }

        let filtered = jit.installedExternalApps.filter { app in
            if !includeSystem && app.isSystemApp {
                return false
            }
            if !query.isEmpty {
                return app.displayName.localizedCaseInsensitiveContains(query)
                    || app.bundleID.localizedCaseInsensitiveContains(query)
            }
            return true
        }

        if filtered.isEmpty {
            return LCAgentToolExecutionOutcome(
                content: "No external installed apps matched (total cached: \(jit.installedExternalApps.count), include_system=\(includeSystem))."
            )
        }

        var lines = ["External Installed Apps (\(filtered.count)):"]
        for app in filtered {
            let kind = app.isSystemApp ? "system" : "user"
            lines.append("- \(app.displayName) | \(app.bundleID) | v\(app.version) | \(kind)")
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }

    @MainActor
    private static func executeJITLaunchExternalApp(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let bundleID = trimmedArg(args, "bundle_id")
        let displayName = trimmedArg(args, "display_name")
        guard !bundleID.isEmpty else {
            return errorOutcome("jit_launch_external_app requires a non-empty 'bundle_id'.")
        }

        progressHandler?("Launching with Built-In JIT", "Launching \(displayName.isEmpty ? bundleID : displayName)…")
        let jit = LCBuiltInJITService.shared
        await jit.launchExternalAppWithJIT(
            bundleID: bundleID,
            displayName: displayName.isEmpty ? nil : displayName
        )

        switch jit.state {
        case .active(let pid, let bid, let name, let mode):
            return LCAgentToolExecutionOutcome(
                content: "Built-In JIT active for \(name) (\(bid)), PID \(pid), mode: \(mode)."
            )
        case .idle:
            return LCAgentToolExecutionOutcome(
                content: "Built-In JIT attached and detached cleanly for \(displayName.isEmpty ? bundleID : displayName) (\(bundleID))."
            )
        case .failed(let reason):
            return errorOutcome("Built-In JIT launch failed: \(reason)")
        case .connecting(let msg), .attaching(let msg):
            return LCAgentToolExecutionOutcome(content: "Built-In JIT in progress: \(msg)")
        }
    }

    @MainActor
    private static func executeJITDetach() async -> LCAgentToolExecutionOutcome {
        let jit = LCBuiltInJITService.shared
        await jit.detach()
        return LCAgentToolExecutionOutcome(content: "Built-In JIT session detached (state: idle).")
    }

    // MARK: - Shared Helpers

    @MainActor
    private static func ensureAuthenticated(in model: SharedModel) async -> LCAgentToolExecutionOutcome? {
        if model.isHiddenAppUnlocked {
            return nil
        }
        do {
            let ok = try await LCUtils.authenticateUser()
            return ok ? nil : errorOutcome("Authentication was cancelled or failed.")
        } catch {
            return errorOutcome("Authentication failed: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func syncAppVisibilityLists(app: LCAppModel, in model: SharedModel) {
        let schemes = (app.appInfo.urlSchemes() as? [Any]) ?? []
        if app.appInfo.isHidden {
            model.apps.removeAll { $0 == app }
            if !model.hiddenApps.contains(app) {
                model.hiddenApps.append(app)
            }
            if !schemes.isEmpty {
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes").removeObjects(in: schemes)
            }
        } else {
            model.hiddenApps.removeAll { $0 == app }
            if !model.apps.contains(app) {
                model.apps.append(app)
            }
            if !schemes.isEmpty {
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes").addObjects(from: schemes)
            }
        }
    }

    @MainActor
    private static func resolveAppOrError(args: [String: LCJSONValue], in model: SharedModel) -> LCAppModel? {
        LCAgentToolRegistry.findInstalledApp(
            in: model,
            bundleId: trimmedArg(args, "bundle_id"),
            name: trimmedArg(args, "name")
        )
    }

    @MainActor
    private static func resolveContainer(args: [String: LCJSONValue], on app: LCAppModel) -> LCContainer? {
        let query = trimmedArg(args, "container_folder_name")
        if query.isEmpty {
            return app.uiSelectedContainer
        }
        return matchContainer(in: app.uiContainers, query: query)
    }

    @MainActor
    private static func matchContainer(in containers: [LCContainer], query: String) -> LCContainer? {
        if let hit = containers.first(where: { $0.folderName.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        if let hit = containers.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        return containers.first {
            $0.folderName.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    @MainActor
    private static func appBusyError(app: LCAppModel, in model: SharedModel) -> String? {
        if model.activeDebugApp === app {
            return "Close Debug Studio for '\(app.displayName)' first."
        }
        if app.isAppRunning || app.isSigningInProgress {
            return "Wait until '\(app.displayName)' finishes launching or signing."
        }
        for container in app.uiContainers {
            if MultitaskManager.isUsing(container: container.folderName) {
                return "Close '\(app.displayName)' in Multitask before modifying it."
            }
            if let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
                return "'\(app.displayName)' is currently running in \(runningLC)."
            }
        }
        return nil
    }

    @MainActor
    private static func containerInUseError(app: LCAppModel, container: LCContainer, in model: SharedModel) -> String? {
        if model.activeDebugApp === app {
            return "Cannot modify container '\(container.name)' while Debug Studio is open for '\(app.displayName)'."
        }
        if MultitaskManager.isUsing(container: container.folderName) {
            return "Container '\(container.name)' is currently running in Multitask."
        }
        if let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            return "Container '\(container.name)' is currently in use by \(runningLC)."
        }
        return nil
    }

    @MainActor
    private static func resignUnavailableReason(for app: LCAppModel) -> String? {
        if app.uiIs32bit { return "32-bit apps run under emulation and are not re-signed." }
        if app.uiDontSign { return "Signing is disabled in app settings (Don't Sign)." }
        if LCUtils.certificateData() == nil || LCSharedUtils.certificatePassword() == nil {
            return "No JIT-less signing certificate is configured."
        }
        return nil
    }

    @MainActor
    private static func appNotFoundOutcome(model: SharedModel, args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
        return errorOutcome("Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available: \(sample.isEmpty ? "(none)" : sample)")
    }

    @MainActor
    private static func containerNotFoundOutcome(app: LCAppModel, query: String) -> LCAgentToolExecutionOutcome {
        if query.isEmpty {
            return errorOutcome("App '\(app.displayName)' has no selected container. Specify 'container_folder_name' or create one first.")
        }
        let list = app.uiContainers.map { "\($0.name) [\($0.folderName)]" }.joined(separator: ", ")
        return errorOutcome("Container '\(query)' not found on '\(app.displayName)'. Available: \(list.isEmpty ? "(none)" : list)")
    }

    private static func exportsDirectoryURL() -> URL {
        LCPath.docPath.appendingPathComponent(exportsFolderName, isDirectory: true)
    }

    private static func nextAvailableFileURL(in directory: URL, fileName: String, fileManager fm: FileManager) -> URL {
        let proposed = directory.appendingPathComponent(fileName)
        if !fm.fileExists(atPath: proposed.path) { return proposed }
        let ext = proposed.pathExtension
        let stem = proposed.deletingPathExtension().lastPathComponent
        var idx = 2
        while true {
            let candidate = directory.appendingPathComponent(ext.isEmpty ? "\(stem)-\(idx)" : "\(stem)-\(idx).\(ext)")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            idx += 1
        }
    }

    private static func resolveSafeRelativePath(rootURL: URL, relativePath: String) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw "Root directory does not exist."
        }
        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = canonicalRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw "Blocked unsafe or absolute path '\(relativePath)'."
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw "Blocked empty path."
        }
        var cursor = canonicalRoot
        for comp in components {
            guard !comp.isEmpty, comp != ".", comp != ".." else {
                throw "Blocked path traversal in '\(relativePath)'."
            }
            cursor.appendPathComponent(comp)
            if let values = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                throw "Blocked symbolic link in path '\(relativePath)'."
            }
            if fm.fileExists(atPath: cursor.path) {
                let resolved = cursor.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolved.hasPrefix(rootPrefix) else {
                    throw "Blocked out-of-root path '\(relativePath)'."
                }
            }
        }
        let finalURL = cursor.resolvingSymlinksInPath().standardizedFileURL
        guard finalURL.path.hasPrefix(rootPrefix), finalURL.path != rootPath else {
            throw "Blocked out-of-root path '\(relativePath)'."
        }
        return finalURL
    }

    private static func resolveAllowedPlistInputPath(
        _ rawPath: String,
        isHiddenUnlocked: Bool,
        allowedTargetBundleURL: URL?
    ) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"), !trimmed.contains("\0") else {
            throw "Invalid plist path '\(rawPath)'."
        }
        let allowedRoots: [(prefix: String, url: URL)] = [
            ("documents/", LCPath.docPath),
            ("studioprojects/", LCPath.studioProjectsPath),
            ("appgroup/", LCPath.lcGroupDocPath),
            ("tmp/", FileManager.default.temporaryDirectory)
        ]

        let resolved: URL
        if trimmed.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL
            guard allowedRoots.contains(where: { isInside(candidate, root: $0.url) }) else {
                throw "Blocked out-of-sandbox plist path '\(rawPath)'."
            }
            resolved = candidate
        } else {
            let lowered = trimmed.lowercased()
            if let match = allowedRoots.first(where: { lowered.hasPrefix($0.prefix) }) {
                let remainder = String(trimmed.dropFirst(match.prefix.count))
                resolved = try resolveSafeRelativePath(rootURL: match.url, relativePath: remainder)
            } else if let found = allowedRoots.compactMap({ try? resolveSafeRelativePath(rootURL: $0.url, relativePath: trimmed) })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                resolved = found
            } else {
                throw "Could not find '\(rawPath)' inside Documents/, StudioProjects/, AppGroup/, or tmp/."
            }
        }

        if blockedPlistFilenames.contains(resolved.lastPathComponent.lowercased()) {
            throw "Reading '\(resolved.lastPathComponent)' is not allowed."
        }
        if !isHiddenUnlocked {
            let inTargetBundle = allowedTargetBundleURL.map { isInside(resolved, root: $0) } ?? false
            let protectedRoots = [LCPath.bundlePath, LCPath.lcGroupBundlePath, LCPath.dataPath, LCPath.lcGroupDataPath]
            if !inTargetBundle && protectedRoots.contains(where: { isInside(resolved, root: $0) }) {
                throw "Cannot read plist from another app's bundle or data directory while locked/hidden apps are locked."
            }
        }
        return resolved
    }

    private static func resolveAllowedSandboxCertificatePath(
        _ rawPath: String,
        isHiddenUnlocked: Bool
    ) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"), !trimmed.contains("\0") else {
            throw "Invalid certificate path '\(rawPath)'."
        }
        let allowedRoots: [(prefix: String, url: URL)] = [
            ("documents/", LCPath.docPath),
            ("studioprojects/", LCPath.studioProjectsPath),
            ("appgroup/", LCPath.lcGroupDocPath),
            ("tmp/", FileManager.default.temporaryDirectory)
        ]

        let resolved: URL
        if trimmed.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL
            guard allowedRoots.contains(where: { isInside(candidate, root: $0.url) }) else {
                throw "Blocked out-of-sandbox certificate path '\(rawPath)'."
            }
            resolved = candidate
        } else {
            let lowered = trimmed.lowercased()
            if let match = allowedRoots.first(where: { lowered.hasPrefix($0.prefix) }) {
                let remainder = String(trimmed.dropFirst(match.prefix.count))
                resolved = try resolveSafeRelativePath(rootURL: match.url, relativePath: remainder)
            } else if let found = allowedRoots.compactMap({ try? resolveSafeRelativePath(rootURL: $0.url, relativePath: trimmed) })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) {
                resolved = found
            } else {
                throw "Could not find '\(rawPath)' inside Documents/, StudioProjects/, AppGroup/, or tmp/."
            }
        }

        if !isHiddenUnlocked {
            let protectedRoots = [LCPath.bundlePath, LCPath.lcGroupBundlePath, LCPath.dataPath, LCPath.lcGroupDataPath]
            if protectedRoots.contains(where: { isInside(resolved, root: $0) }) {
                throw "Cannot read certificate from an app bundle or data container while locked/hidden apps are locked."
            }
        }
        return resolved
    }

    private static func isInside(_ url: URL, root: URL) -> Bool {
        let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        return url.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(prefix)
    }

    private static func isValidURLScheme(_ scheme: String) -> Bool {
        guard let first = scheme.unicodeScalars.first,
              (first.value >= 97 && first.value <= 122) else {
            return false
        }
        return scheme.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 97 && scalar.value <= 122) ||
            (scalar.value >= 48 && scalar.value <= 57) ||
            scalar == "+" || scalar == "-" || scalar == "."
        }
    }

    private static func canonicalKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    private static func exactInt64(_ value: LCJSONValue) -> Int64? {
        switch value {
        case .int(let i):
            return Int64(i)
        case .double(let d):
            guard d.isFinite, d.rounded(.towardZero) == d,
                  d >= Double(Int64.min), d < Double(Int64.max) else {
                return nil
            }
            return Int64(d)
        default:
            return nil
        }
    }

    private static func coerceStringValue(_ value: LCJSONValue) -> String? {
        switch value {
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .double(let d): return d.isFinite ? String(d) : nil
        default: return nil
        }
    }

    private static func parseBoolString(_ raw: String) -> Bool? {
        switch raw.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
    }

    private static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private static func formatDate(_ date: Date?) -> String {
        guard let date else { return "never" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: message, isError: true)
    }

    private static func schema(
        properties: [String: LCJSONValue],
        required: [String]
    ) -> [String: LCJSONValue] {
        var dict: [String: LCJSONValue] = [
            "type": .string("object"),
            "properties": .object(properties)
        ]
        if !required.isEmpty {
            dict["required"] = .array(required.map { .string($0) })
        }
        return dict
    }

    private static func prop(_ type: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string(type),
            "description": .string(description)
        ])
    }

    private static func enumProp(_ values: [String], _ description: String) -> LCJSONValue {
        .object([
            "type": .string("string"),
            "enum": .array(values.map { .string($0) }),
            "description": .string(description)
        ])
    }

    private static func stringArrayProp(_ description: String) -> LCJSONValue {
        .object([
            "type": .string("array"),
            "items": .object(["type": .string("string")]),
            "description": .string(description)
        ])
    }
}
