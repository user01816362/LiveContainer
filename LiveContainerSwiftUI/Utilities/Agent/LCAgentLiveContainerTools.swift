//
//  LCAgentLiveContainerTools.swift
//  LiveContainerSwiftUI
//
//  Full LiveContainer expert toolset for the on-device AI Agent:
//  installed app inspection & settings, multitask execution & window control,
//  IPA/.app installation, safe uninstallation, re-signing, data container
//  lifecycle, cache/temp cleanup, sandboxed container file write/delete,
//  tweaks management, AltStore/SideStore sources, download queue control,
//  and system/certificate/storage diagnostics.
//

import Combine
import Foundation
import UIKit
import os

enum LCAgentLiveContainerToolError: LocalizedError, Sendable {
    case authenticationRequired(String)
    case externalContainerUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .authenticationRequired(let message), .externalContainerUnavailable(let message):
            return message
        }
    }
}

enum LCAgentLiveContainerTools {
    private static let protectedTweakNames: Set<String> = [
        "tweakloader.dylib",
        "tweakinfo.plist"
    ]
    private static let protectedContainerFiles: Set<String> = [
        "lccontainerinfo.plist"
    ]
    private static let disabledSuffix = ".disabled"

    private enum ToolResolution<T: Sendable>: Sendable {
        case success(T)
        case failure(LCAgentToolExecutionOutcome)
    }

    // MARK: - Shared Security & Container Access Helpers

    @MainActor
    static func requireUnlockedIfNeeded(_ app: LCAppModel) async throws {
        let model = DataManager.shared.model
        guard (app.uiIsLocked || app.uiIsHidden) && !model.isHiddenAppUnlocked else {
            return
        }
        let authenticated: Bool
        do {
            authenticated = try await LCUtils.authenticateUser()
        } catch {
            throw LCAgentLiveContainerToolError.authenticationRequired(
                "Authentication failed for locked app '\(app.displayName)': \(error.localizedDescription)"
            )
        }
        guard authenticated else {
            throw LCAgentLiveContainerToolError.authenticationRequired(
                "Authentication cancelled or denied for locked app '\(app.displayName)'."
            )
        }
    }

    @MainActor
    static func resolveAccessibleContainerURL(_ container: LCContainer) throws -> (url: URL, stopAccess: @Sendable () -> Void) {
        guard let bookmarkData = container.storageBookMark else {
            return (container.containerURL, {})
        }

        var candidateURL = container.resolvedContainerURL
        var resolvedFresh = false
        if candidateURL == nil {
            do {
                var isStale = false
                let resolved = try URL(
                    resolvingBookmarkData: bookmarkData,
                    options: [],
                    relativeTo: nil,
                    bookmarkDataIsStale: &isStale
                )
                container.resolvedContainerURL = resolved
                container.bookmarkResolved = true
                candidateURL = resolved
                resolvedFresh = true
            } catch {
                throw LCAgentLiveContainerToolError.externalContainerUnavailable(
                    "Unable to resolve external storage bookmark for container '\(container.name)' [\(container.folderName)]: \(error.localizedDescription)"
                )
            }
        }

        guard let initialURL = candidateURL else {
            throw LCAgentLiveContainerToolError.externalContainerUnavailable(
                "External storage container '\(container.name)' [\(container.folderName)] has no resolved URL."
            )
        }

        let finalURL: URL
        if initialURL.startAccessingSecurityScopedResource() {
            finalURL = initialURL
        } else if !resolvedFresh,
                  let refreshed = try? { () throws -> URL in
                      var isStale = false
                      return try URL(
                          resolvingBookmarkData: bookmarkData,
                          options: [],
                          relativeTo: nil,
                          bookmarkDataIsStale: &isStale
                      )
                  }(),
                  refreshed.startAccessingSecurityScopedResource() {
            container.resolvedContainerURL = refreshed
            container.bookmarkResolved = true
            finalURL = refreshed
        } else {
            throw LCAgentLiveContainerToolError.externalContainerUnavailable(
                "Unable to access external storage container '\(container.name)' [\(container.folderName)] (security-scoped access denied)."
            )
        }

        let stopped = OSAllocatedUnfairLock(initialState: false)
        return (finalURL, {
            let shouldStop = stopped.withLock { already -> Bool in
                if already { return false }
                already = true
                return true
            }
            if shouldStop {
                finalURL.stopAccessingSecurityScopedResource()
            }
        })
    }

    // MARK: - Tool Definitions (18 LiveContainer Expert Tools)

    static var toolDefinitions: [LCAgentToolDefinition] {
        [
            // 1. App inspection & settings
            LCAgentToolDefinition(
                name: "app_get_details",
                description: "Get comprehensive details for an installed LiveContainer app: bundle/version/executable metadata, storage sizes (bundle/data/cache), URL schemes, app extensions, all per-app settings, signing/JIT/multitask state, and all data containers.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or relative .app folder name of the installed app."),
                        "name": prop("string", "Display name of the installed app (used if bundle_id is omitted).")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "app_update_settings",
                description: "Safely update one or more per-app settings on an installed LiveContainer app (persisted to LCAppInfo.plist) and return a before/after diff.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or relative .app folder name of the installed app."),
                        "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                        "settings": .object([
                            "type": .string("object"),
                            "description": .string("Map of per-app settings to update."),
                            "properties": .object([
                                "tweak_folder": prop("string", "Subfolder under Tweaks/, or 'none'/'' to clear."),
                                "dont_inject_tweak_loader": prop("boolean", "Skip injecting TweakLoader."),
                                "dont_load_tweak_loader": prop("boolean", "Skip loading TweakLoader at launch."),
                                "export_tweak_symbols_globally": prop("boolean", "Export tweak symbols globally."),
                                "dont_sign": prop("boolean", "Skip code signing."),
                                "use_lc_bundle_id": prop("boolean", "Use LiveContainer's bundle ID."),
                                "do_use_lc_bundle_id": prop("boolean", "Alias for use_lc_bundle_id."),
                                "hide_live_container": prop("boolean", "Hide LiveContainer from guest app."),
                                "spoof_sdk_version": prop("boolean", "Spoof SDK version."),
                                "fix_file_picker_new": prop("boolean", "Enable new file picker fix."),
                                "do_symlink_inbox": prop("boolean", "Symlink Documents/Inbox."),
                                "fix_local_notification": prop("boolean", "Fix local notifications."),
                                "fix_background_task_identifiers": prop("boolean", "Fix background task identifiers."),
                                "selected_language": prop("string", "Language code, or 'auto'/'' to reset."),
                                "orientation_lock": enumProp(["disabled", "landscape", "portrait"], "Orientation lock."),
                                "multitask_mode": enumProp(["default", "no", "yes"], "Multitask override (also accepts raw JSON boolean)."),
                                "is_jit_needed": prop("boolean", "Require JIT (64-bit apps)."),
                                "jit_launch_script_js": prop("string", "Custom JIT launch JS script, or '' to clear."),
                                "helper_processes_support": prop("boolean", "Enable helper processes (64-bit apps)."),
                                "classic_mode": prop("boolean", "Enable classic launch mode."),
                                "selected_32bit_emulator": prop("string", "32-bit emulator selection, or '' to clear."),
                                "debug_mode_enabled": prop("boolean", "Enable debug mode."),
                                "auto_clean_cache_on_launch": prop("boolean", "Auto-clean cache on launch."),
                                "remark": prop("string", "User note, or '' to clear.")
                            ])
                        ])
                    ],
                    required: ["settings"]
                )
            ),

            // 2. App execution & multitask window control
            LCAgentToolDefinition(
                name: "run_app",
                description: "Launch an installed LiveContainer app. Defaults to 'multitask' mode so Agent Chat remains open with realtime feedback unless 'fullscreen' or 'default' is requested.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or relative .app folder name of the installed app."),
                        "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                        "mode": enumProp(["multitask", "fullscreen", "default"], "Launch mode: 'multitask' (default, keeps Chat open), 'fullscreen', or 'default' (uses app's configured setting)."),
                        "container_folder_name": prop("string", "Optional container folderName or display name to launch with."),
                        "url": prop("string", "Optional URL scheme string to hand off on launch."),
                        "force_jit": prop("boolean", "Optional override forcing JIT on or off for this launch.")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "list_running_apps",
                description: "List running Multitask guest apps across Virtual and Native windows with PID, bundle ID, container UUID, and window state.",
                inputSchema: schema(
                    properties: [
                        "include_debug": prop("boolean", "Include active Debug Studio app if open (default true).")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "control_running_app",
                description: "Focus, minimize, minimize all, or cleanly terminate running Multitask guest apps.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["focus", "minimize", "minimize_all", "terminate"], "Control action to execute."),
                        "bundle_id": prop("string", "Bundle identifier of the running app (not needed for minimize_all)."),
                        "name": prop("string", "Display name of the running app (used if data_uuid/bundle_id omitted)."),
                        "data_uuid": prop("string", "Exact running container UUID from list_running_apps.")
                    ],
                    required: ["action"]
                )
            ),

            // 3. Install, uninstall & re-sign
            LCAgentToolDefinition(
                name: "install_ipa",
                description: "Install a local .ipa, .tipa, or compiled .app bundle located inside LiveContainer's Documents/, StudioProjects/, AppGroup/, or tmp/ directories with realtime progress updates.",
                inputSchema: schema(
                    properties: [
                        "path": prop("string", "Path to the .ipa, .tipa, or .app bundle (relative to Documents/, StudioProjects/, AppGroup/, or tmp/, or an absolute path inside those sandbox roots)."),
                        "replace_existing": prop("boolean", "When true (default), replaces an existing installed app with the same bundle ID; when false, installs a separate clone if one already exists.")
                    ],
                    required: ["path"]
                )
            ),
            LCAgentToolDefinition(
                name: "uninstall_app",
                description: "Permanently uninstall a private installed LiveContainer app (and optionally its data containers, Keychain items, and WebKit data stores). DESTRUCTIVE: requires confirm=true.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or relative .app folder name of the app to uninstall."),
                        "name": prop("string", "Display name of the app to uninstall (used if bundle_id is omitted)."),
                        "delete_data": prop("boolean", "Also delete bound local data containers, Keychain entries, and WebKit stores (default true). External bookmark files on disk are always preserved."),
                        "preserve_external_state": prop("boolean", "When true, skip Keychain/WebKit wipe for external bookmark containers (default false)."),
                        "confirm": prop("boolean", "Must be explicitly true to execute uninstallation.")
                    ],
                    required: ["confirm"]
                )
            ),
            LCAgentToolDefinition(
                name: "resign_app",
                description: "Re-patch and code-sign an installed LiveContainer app (and its assigned/global tweaks) with realtime signing progress.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or relative .app folder name of the app."),
                        "name": prop("string", "Display name of the app (used if bundle_id is omitted)."),
                        "force": prop("boolean", "Force re-signing even if existing signature looks valid (default true).")
                    ],
                    required: []
                )
            ),

            // 4. Data containers, cache cleanup & sandboxed data file mutations
            LCAgentToolDefinition(
                name: "app_list_containers",
                description: "List data containers for an installed app (or all apps if omitted) with disk sizes, active/default status, unused orphan folders in Data/Application, and App Group folders in Data/AppGroup.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Optional bundle identifier to filter to one app."),
                        "name": prop("string", "Optional display name to filter to one app."),
                        "include_unused": prop("boolean", "Include unused orphan data folders and App Group folders (default true).")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "app_manage_container",
                description: "Manage app data containers: create, select, set_default, rename, unbind, bind_unused, wipe_keychain, clear_data, delete, or cleanup_unused (private & shared). Destructive actions ('wipe_keychain', 'clear_data', 'delete', 'cleanup_unused') require confirm=true.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["create", "select", "set_default", "rename", "unbind", "bind_unused", "wipe_keychain", "clear_data", "delete", "cleanup_unused"], "Container management action."),
                        "bundle_id": prop("string", "Target app bundle ID (not required for cleanup_unused)."),
                        "name": prop("string", "Target app display name (if bundle_id omitted)."),
                        "container_folder_name": prop("string", "Container folderName UUID or display name (exact orphan folder name for bind_unused)."),
                        "container_name": prop("string", "Display name for 'create' or 'rename'."),
                        "wipe_keychain": prop("boolean", "Also wipe container Keychain on 'clear_data' (default false)."),
                        "confirm": prop("boolean", "Required true for 'wipe_keychain', 'clear_data', 'delete', and 'cleanup_unused'.")
                    ],
                    required: ["action"]
                )
            ),
            LCAgentToolDefinition(
                name: "app_clear_cache",
                description: "Clear caches, temp files, host caches, or icon caches, reporting items/bytes freed. Preserves WebKit stores, active guest host-tmp folders, active LCStaging sessions, StudioModuleCache, and LCDownloads while any download is incomplete.",
                inputSchema: schema(
                    properties: [
                        "scope": enumProp(["app", "all_apps", "temp", "host_caches", "icons", "all"], "Cleanup scope."),
                        "bundle_id": prop("string", "Target app bundle ID (required for scope='app')."),
                        "name": prop("string", "Target app display name (if bundle_id omitted for scope='app')."),
                        "reset_autoclean_stats": prop("boolean", "Reset recorded auto-clean savings stats for cleared app(s) (default false).")
                    ],
                    required: ["scope"]
                )
            ),
            LCAgentToolDefinition(
                name: "app_write_data_file",
                description: "Write UTF-8 text/JSON/plist files, create directories, or rename items strictly inside an app's data container (blocks LCContainerInfo.plist and path traversal).",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["write", "mkdir", "rename"], "File operation (default 'write')."),
                        "bundle_id": prop("string", "Installed app bundle ID or folder name."),
                        "name": prop("string", "Installed app display name (if bundle_id omitted)."),
                        "path": prop("string", "Relative path inside the data container."),
                        "content": prop("string", "Full UTF-8 text content (required for 'write')."),
                        "new_name": prop("string", "New single-component name in the same directory (required for 'rename')."),
                        "preserve_plist_format": prop("boolean", "For 'write', parse XML plist and preserve existing binary/XML format (default false)."),
                        "container_folder_name": prop("string", "Optional container folderName/name (defaults to active container).")
                    ],
                    required: ["path"]
                )
            ),
            LCAgentToolDefinition(
                name: "app_delete_data_file",
                description: "Delete a file or directory strictly inside an installed app's data container (blocks LCContainerInfo.plist and root container deletion). DESTRUCTIVE: requires confirm=true.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or folder name of the installed app."),
                        "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                        "path": prop("string", "Relative file or folder path inside the app's data container."),
                        "container_folder_name": prop("string", "Optional container folderName/name (defaults to active selected container)."),
                        "confirm": prop("boolean", "Must be explicitly true to execute deletion.")
                    ],
                    required: ["path", "confirm"]
                )
            ),

            // 5. Tweaks management
            LCAgentToolDefinition(
                name: "tweaks_list",
                description: "List tweak folders, .dylib tweaks, and .framework bundles in Tweaks/ (and optionally shared App Group tweaks) with enabled state, size, signature status, and assigned apps.",
                inputSchema: schema(
                    properties: [
                        "folder": prop("string", "Optional tweak subfolder name inside Tweaks/ to inspect."),
                        "include_shared": prop("boolean", "Also include shared App Group tweaks discovered by LCTweakDependencyResolver (default false).")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "tweak_manage",
                description: "Manage tweaks: create_folder, assign_to_app, enable, disable, sign_folder, install_local, delete (confirm=true), inspect, rename, move, copy, or extract_from_app. Protects TweakLoader.dylib & TweakInfo.plist.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["create_folder", "assign_to_app", "enable", "disable", "sign_folder", "install_local", "delete", "inspect", "rename", "move", "copy", "extract_from_app"], "Tweak management action."),
                        "folder": prop("string", "Tweak subfolder name (omit for global root; '' or 'none' with assign_to_app to unassign)."),
                        "name": prop("string", "Tweak file/framework/folder name (or folder name for create_folder)."),
                        "new_name": prop("string", "New single-component name for 'rename'."),
                        "destination_folder": prop("string", "Destination tweak subfolder for 'move'/'copy'/'extract_from_app' ('' for global root)."),
                        "items": arrayProp("string", "Specific .dylib/.framework names or relative paths for 'extract_from_app' (omit for all)."),
                        "bundle_id": prop("string", "App bundle ID for 'assign_to_app' or 'extract_from_app'."),
                        "app_name": prop("string", "App display name (if bundle_id omitted)."),
                        "path": prop("string", "Local path inside Documents/, StudioProjects/, AppGroup/, or tmp/ for 'install_local' or 'inspect'."),
                        "confirm": prop("boolean", "Required true for destructive 'delete' action.")
                    ],
                    required: ["action"]
                )
            ),

            // 6. AltStore / SideStore sources & download queue
            LCAgentToolDefinition(
                name: "sources_manage",
                description: "Manage AltStore/SideStore sources: list, search, updates, versions, install_version (confirm=true on downgrade), ignore_update, unignore_update, refresh (all or single url), add (http/https), or remove (confirm=true).",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["list", "search", "updates", "versions", "install_version", "ignore_update", "unignore_update", "refresh", "add", "remove"], "Sources action."),
                        "query": prop("string", "Search query (for 'search')."),
                        "url": prop("string", "Source URL/name (for 'add', 'remove', optional single-source 'refresh', or 'install_version' source filter)."),
                        "bundle_id": prop("string", "App bundle ID (for 'versions', 'install_version', 'ignore_update', 'unignore_update')."),
                        "name": prop("string", "Installed app display name fallback."),
                        "version": prop("string", "Target version string (for 'install_version', or optional explicit 'ignore_update')."),
                        "build_version": prop("string", "Optional build version disambiguator."),
                        "ignore_update": prop("boolean", "Ignore newer updates up to latest after 'install_version' (default false)."),
                        "refresh": prop("boolean", "Ensure sources are refreshed before reading cached data (default false)."),
                        "confirm": prop("boolean", "Required true for 'remove' and 'install_version' downgrades.")
                    ],
                    required: ["action"]
                )
            ),
            LCAgentToolDefinition(
                name: "downloads_manage",
                description: "Inspect and control the background download/install queue: list, download_ipa (http/https), download_tweak, update_app, update_all, pause, resume, cancel, retry, or clear_completed.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["list", "download_ipa", "download_tweak", "update_app", "update_all", "pause", "resume", "cancel", "retry", "clear_completed"], "Download queue action."),
                        "url": prop("string", "HTTP/HTTPS download URL (for 'download_ipa' or 'download_tweak')."),
                        "display_name": prop("string", "Optional display label for the download task."),
                        "bundle_id": prop("string", "Target app bundle ID (for 'update_app' or in-place 'download_ipa')."),
                        "source_url": prop("string", "Optional HTTP/HTTPS AltStore source URL metadata for 'download_ipa'."),
                        "version": prop("string", "Optional marketing version metadata for 'download_ipa'."),
                        "build_version": prop("string", "Optional build version metadata for 'download_ipa'."),
                        "tweak_folder": prop("string", "Optional destination subfolder inside Tweaks/ for 'download_tweak'."),
                        "task_id": prop("string", "Download task UUID or prefix (for 'pause', 'resume', 'cancel', 'retry').")
                    ],
                    required: ["action"]
                )
            ),

            // 7. System, certificate & storage diagnostics
            LCAgentToolDefinition(
                name: "livecontainer_diagnostics",
                description: "Run LiveContainer diagnostics: version, store, instance status, app group, installed LC2/LC3 schemes, JIT-less & cert status (never returns raw cert/password), multitask state, optional cert/JIT-less checks, entitlements, and storage breakdown.",
                inputSchema: schema(
                    properties: [
                        "validate_cert": prop("boolean", "Perform live certificate validation (15s timeout, default false)."),
                        "test_jitless": prop("boolean", "Run JIT-less signing test via LCUtils.validateJITLessSetup (default false)."),
                        "include_entitlements": prop("boolean", "Include host and LiveProcess.appex entitlement XML (default false)."),
                        "include_storage": prop("boolean", "Compute full storage breakdown via LCStorageManagementModel (default true).")
                    ],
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
        case "app_get_details":
            return await executeAppGetDetails(args: args)
        case "app_update_settings":
            return await executeAppUpdateSettings(args: args)
        case "run_app":
            return await executeRunApp(args: args, progressHandler: progressHandler)
        case "list_running_apps":
            return await executeListRunningApps(args: args)
        case "control_running_app":
            return await executeControlRunningApp(args: args)
        case "install_ipa":
            return await executeInstallIPA(args: args, progressHandler: progressHandler)
        case "uninstall_app":
            return await executeUninstallApp(args: args)
        case "resign_app":
            return await executeResignApp(args: args, progressHandler: progressHandler)
        case "app_list_containers":
            return await executeAppListContainers(args: args)
        case "app_manage_container":
            return await executeAppManageContainer(args: args)
        case "app_clear_cache":
            return await executeAppClearCache(args: args, progressHandler: progressHandler)
        case "app_write_data_file":
            return await executeAppWriteDataFile(args: args)
        case "app_delete_data_file":
            return await executeAppDeleteDataFile(args: args)
        case "tweaks_list":
            return await executeTweaksList(args: args)
        case "tweak_manage":
            return await executeTweakManage(args: args, progressHandler: progressHandler)
        case "sources_manage":
            return await executeSourcesManage(args: args, progressHandler: progressHandler)
        case "downloads_manage":
            return await executeDownloadsManage(args: args)
        case "livecontainer_diagnostics":
            return await executeDiagnostics(args: args, progressHandler: progressHandler)
        default:
            return nil
        }
    }

    // MARK: - 1. app_get_details

    private struct AppDetailsSnapshot: Sendable {
        struct ContainerSnap: Sendable {
            let folderName: String
            let name: String
            let isDefault: Bool
            let isSelected: Bool
            let isShared: Bool
            let isExternal: Bool
            let keychainGroupId: Int
            let inUseMultitask: Bool
            let inUseOtherLC: String?
            let isolateAppGroup: Bool
            let isolateWebViewData: Bool
            let strictTestMode: Bool
            let spoofProfileEnabled: Bool
            let url: URL?
            let accessError: String?
            let stopAccess: @Sendable () -> Void
        }

        let displayName: String
        let bundleId: String
        let version: String
        let shortVersion: String
        let buildVersion: String
        let executableName: String?
        let minimumOSVersion: String?
        let relativeBundlePath: String
        let bundlePath: String?
        let isRunning: Bool
        let runningInMultitask: Bool
        let debugStudioOpen: Bool
        let isSigningInProgress: Bool
        let shouldLaunchInMultitaskMode: Bool
        let isShared: Bool
        let isLocked: Bool
        let isHidden: Bool
        let is32bit: Bool
        let sourceURL: String?
        let installedSourceVersion: String?
        let installedSourceBuildVersion: String?
        let ignoredUpdateVersion: String?
        let updateAvailable: String?
        let availableVersionsCount: Int
        let supportedLanguages: [String]
        let hasOriginalMetadataBackup: Bool
        let installationDate: Date?
        let lastLaunched: Date?
        let autoCleanTotalBytesSaved: Int64
        let autoClean7dBytesSaved: Int64
        let autoClean30dBytesSaved: Int64
        let urlSchemes: [String]
        let extensions: [String]
        let settingsLines: [String]
        let containers: [ContainerSnap]
    }

    private static func executeAppGetDetails(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide either 'bundle_id' or 'name' to inspect an installed app.")
        }

        await AltStoreSourcesViewModel.shared.ensureSourcesLoaded(refreshIfNeeded: false)

        let snapshotResult: ToolResolution<AppDetailsSnapshot> = await MainActor.run {
            let model = DataManager.shared.model
            guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                return .failure(appNotFoundOutcome(model: model, bundleId: bundleId, name: name))
            }

            let info = app.appInfo
            if let bp = info.bundlePath(), !bp.isEmpty, FileManager.default.fileExists(atPath: bp) {
                try? app.loadSupportedLanguages()
            }
            let supportedLanguages = (app.supportedLanguages ?? []).sorted()
            let hasOriginalBackup = info.hasOriginalMetadataBackup()

            let runningInMultitask = app.uiContainers.contains { MultitaskManager.isUsing(container: $0.folderName) }
            let schemes = (info.urlSchemes() as? [String]) ?? []
            let extensions = info.appExtensionNames()
            let defaultFolder = app.uiDefaultDataFolder ?? info.dataUUID
            let selectedFolder = app.uiSelectedContainer?.folderName

            let containers: [AppDetailsSnapshot.ContainerSnap] = app.uiContainers.map { c in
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
                return AppDetailsSnapshot.ContainerSnap(
                    folderName: c.folderName,
                    name: c.name,
                    isDefault: c.folderName == defaultFolder,
                    isSelected: c.folderName == selectedFolder,
                    isShared: c.isShared,
                    isExternal: c.storageBookMark != nil,
                    keychainGroupId: c.keychainGroupId,
                    inUseMultitask: MultitaskManager.isUsing(container: c.folderName),
                    inUseOtherLC: LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName),
                    isolateAppGroup: c.isolateAppGroup,
                    isolateWebViewData: c.isolateWebViewData,
                    strictTestMode: c.strictTestMode,
                    spoofProfileEnabled: c.spoofProfileEnabled,
                    url: resolvedURL,
                    accessError: accessError,
                    stopAccess: stopAccess
                )
            }

            let jitScriptSummary: String
            if let script = app.jitLaunchScriptJs, !script.isEmpty {
                jitScriptSummary = "set (\(script.count) chars)"
            } else {
                jitScriptSummary = "(none)"
            }

            let settingsLines: [String] = [
                "  - tweak_folder: \(app.uiTweakFolder ?? "(none)")",
                "  - dont_inject_tweak_loader: \(app.uiDontInjectTweakLoader)",
                "  - dont_load_tweak_loader: \(app.uiDontLoadTweakLoader)",
                "  - export_tweak_symbols_globally: \(app.uiExportTweakSymbolsGlobally)",
                "  - dont_sign: \(app.uiDontSign)",
                "  - use_lc_bundle_id: \(app.uiUseLCBundleId)",
                "  - hide_live_container: \(app.uiHideLiveContainer)",
                "  - spoof_sdk_version: \(app.uiSpoofSDKVersion)",
                "  - fix_file_picker_new: \(app.uiFixFilePickerNew)",
                "  - do_symlink_inbox: \(app.uiDoSymlinkInbox)",
                "  - fix_local_notification: \(app.uiFixLocalNotification)",
                "  - fix_background_task_identifiers: \(app.uiFixBackgroundTaskIdentifiers)",
                "  - selected_language: \(app.uiSelectedLanguage.isEmpty ? "auto" : app.uiSelectedLanguage)",
                "  - orientation_lock: \(orientationLockName(app.uiOrientationLock))",
                "  - multitask_mode: \(multitaskSpecifiedName(app.uiIsMultitaskModeSpecificed)) (effective shouldLaunchInMultitaskMode=\(app.shouldLaunchInMultitaskMode))",
                "  - is_jit_needed: \(app.uiIsJITNeeded)",
                "  - jit_launch_script_js: \(jitScriptSummary)",
                "  - helper_processes_support: \(app.uiHelperProcessesSupport)",
                "  - classic_mode: \(app.uiClassicMode)",
                "  - selected_32bit_emulator: \(app.uiSelected32BitEmulator.isEmpty ? "(none)" : app.uiSelected32BitEmulator)",
                "  - debug_mode_enabled: \(app.uiDebugModeEnabled)",
                "  - auto_clean_cache_on_launch: \(app.uiAutoCleanCacheOnLaunch)",
                "  - remark: \(app.uiRemark.isEmpty ? "(none)" : app.uiRemark)"
            ]

            let rawSource: String? = info.sourceURL
            let cleanSource = (rawSource?.isEmpty == false) ? rawSource : nil
            let cleanInstalledSourceVer = (info.installedSourceVersion?.isEmpty == false) ? info.installedSourceVersion : nil
            let cleanInstalledSourceBuild = (info.installedSourceBuildVersion?.isEmpty == false) ? info.installedSourceBuildVersion : nil
            let cleanIgnoredUpdate = (info.ignoredUpdateVersion?.isEmpty == false) ? info.ignoredUpdateVersion : nil

            let sourcesVM = AltStoreSourcesViewModel.shared
            let updateCandidate = sourcesVM.updateCandidate(for: app)
            let updateAvailable = updateCandidate.map { "\($0.latestDisplayVersion) (from \($0.sourceName))" }
            let availableVersionsCount = sourcesVM.availableVersionCount(forBundleId: app.bundleIdentifier)

            return .success(AppDetailsSnapshot(
                displayName: info.displayName() ?? app.displayName,
                bundleId: app.bundleIdentifier,
                version: info.version() ?? app.version,
                shortVersion: info.shortVersion() ?? "",
                buildVersion: info.buildVersion() ?? "",
                executableName: info.executableName(),
                minimumOSVersion: info.minimumOSVersion(),
                relativeBundlePath: info.relativeBundlePath ?? "",
                bundlePath: info.bundlePath(),
                isRunning: app.isAppRunning || runningInMultitask,
                runningInMultitask: runningInMultitask,
                debugStudioOpen: model.activeDebugApp === app,
                isSigningInProgress: app.isSigningInProgress,
                shouldLaunchInMultitaskMode: app.shouldLaunchInMultitaskMode,
                isShared: app.uiIsShared,
                isLocked: app.uiIsLocked,
                isHidden: app.uiIsHidden,
                is32bit: info.is32bit,
                sourceURL: cleanSource,
                installedSourceVersion: cleanInstalledSourceVer,
                installedSourceBuildVersion: cleanInstalledSourceBuild,
                ignoredUpdateVersion: cleanIgnoredUpdate,
                updateAvailable: updateAvailable,
                availableVersionsCount: availableVersionsCount,
                supportedLanguages: supportedLanguages,
                hasOriginalMetadataBackup: hasOriginalBackup,
                installationDate: info.installationDate,
                lastLaunched: info.lastLaunched,
                autoCleanTotalBytesSaved: info.autoCleanTotalBytesSaved,
                autoClean7dBytesSaved: info.autoCleanBytesSaved(inLastDays: 7),
                autoClean30dBytesSaved: info.autoCleanBytesSaved(inLastDays: 30),
                urlSchemes: schemes,
                extensions: extensions,
                settingsLines: settingsLines,
                containers: containers
            ))
        }

        let snap: AppDetailsSnapshot
        switch snapshotResult {
        case .success(let value): snap = value
        case .failure(let err): return err
        }
        defer {
            for c in snap.containers {
                c.stopAccess()
            }
        }

        let storageReport: (bundleBytes: Int64, dataBytes: Int64, cacheBytes: Int64, perContainerBytes: [String: (total: Int64, cache: Int64)]) =
            await Task.detached(priority: .userInitiated) {
                let targets = snap.containers.compactMap { c -> LCAppContainerTarget? in
                    guard let url = c.url else { return nil }
                    return LCAppContainerTarget(url: url, needsSecurityScope: false)
                }
                var bundleSize: Int64 = 0
                var totalDataSize: Int64 = 0
                var cacheSize: Int64 = 0

                if let bundlePath = snap.bundlePath, !bundlePath.isEmpty {
                    if let metrics = try? lcCalculateAppStorageMetrics(bundlePath: bundlePath, containerTargets: targets) {
                        bundleSize = metrics.appOriginalSize
                        totalDataSize = metrics.appDataSize
                    }
                    cacheSize += lcCalculateGeneratedBundleCacheSize(bundleURL: URL(fileURLWithPath: bundlePath, isDirectory: true))
                }

                var perContainer: [String: (total: Int64, cache: Int64)] = [:]
                for c in snap.containers {
                    guard let url = c.url else { continue }
                    let cTotal = (try? lcCalculateItemSize(at: url)) ?? 0
                    let cCache = ((try? lcCalculateItemSize(at: url.appendingPathComponent("Library/Caches", isDirectory: true))) ?? 0)
                        + ((try? lcCalculateItemSize(at: url.appendingPathComponent("tmp", isDirectory: true))) ?? 0)
                    cacheSize += cCache
                    perContainer[c.folderName] = (cTotal, cCache)
                }
                return (bundleSize, totalDataSize, cacheSize, perContainer)
            }.value

        var lines: [String] = [
            "App Details: \(snap.displayName)",
            "- bundle_id: \(snap.bundleId)",
            "- version: \(snap.version) (short=\(snap.shortVersion.isEmpty ? "?" : snap.shortVersion), build=\(snap.buildVersion.isEmpty ? "?" : snap.buildVersion))",
            "- executable: \(snap.executableName ?? "unknown") | minOS: \(snap.minimumOSVersion ?? "unknown") | 32bit: \(snap.is32bit)",
            "- relative_bundle_path: \(snap.relativeBundlePath)",
            "- status: running=\(snap.isRunning) (multitask=\(snap.runningInMultitask)), signing=\(snap.isSigningInProgress), debugStudioOpen=\(snap.debugStudioOpen)",
            "- flags: shared=\(snap.isShared), locked=\(snap.isLocked), hidden=\(snap.isHidden)",
            "- has_original_metadata_backup: \(snap.hasOriginalMetadataBackup)",
            "- storage: total=\(formatBytes(storageReport.bundleBytes + storageReport.dataBytes)) (bundle=\(formatBytes(storageReport.bundleBytes)), data=\(formatBytes(storageReport.dataBytes)), clearable_cache_tmp=\(formatBytes(storageReport.cacheBytes)))",
            "- dates: installed=\(formatDate(snap.installationDate)), lastLaunched=\(formatDate(snap.lastLaunched))",
            "- auto_clean_saved: total=\(formatBytes(snap.autoCleanTotalBytesSaved)), 7d=\(formatBytes(snap.autoClean7dBytesSaved)), 30d=\(formatBytes(snap.autoClean30dBytesSaved))",
            "- updateAvailable: \(snap.updateAvailable ?? "none") | availableVersionsCount: \(snap.availableVersionsCount)"
        ]
        if let src = snap.sourceURL {
            lines.append("- source_url: \(src)")
        }
        if let srcVer = snap.installedSourceVersion {
            lines.append("- installedSourceVersion: \(srcVer)")
        }
        if let srcBuild = snap.installedSourceBuildVersion {
            lines.append("- installedSourceBuildVersion: \(srcBuild)")
        }
        if let ignored = snap.ignoredUpdateVersion {
            lines.append("- ignoredUpdateVersion: \(ignored)")
        }
        lines.append("- supported_languages (\(snap.supportedLanguages.count)): \(snap.supportedLanguages.isEmpty ? "(none)" : snap.supportedLanguages.joined(separator: ", "))")
        lines.append("- url_schemes (\(snap.urlSchemes.count)): \(snap.urlSchemes.isEmpty ? "(none)" : snap.urlSchemes.joined(separator: ", "))")
        lines.append("- app_extensions (\(snap.extensions.count)): \(snap.extensions.isEmpty ? "(none)" : snap.extensions.joined(separator: ", "))")

        lines.append("- containers (\(snap.containers.count)):")
        if snap.containers.isEmpty {
            lines.append("  (none yet — created automatically on first launch)")
        } else {
            for c in snap.containers {
                var badges: [String] = []
                if c.isDefault { badges.append("DEFAULT") }
                if c.isSelected { badges.append("SELECTED") }
                if c.isShared { badges.append("SHARED") }
                if c.isExternal { badges.append("EXTERNAL") }
                if c.inUseMultitask { badges.append("RUNNING_MULTITASK") }
                if let lc = c.inUseOtherLC { badges.append("IN_USE(\(lc))") }
                if c.strictTestMode { badges.append("STRICT_TEST") }
                if c.spoofProfileEnabled { badges.append("SPOOF_PROFILE") }
                if c.isolateAppGroup { badges.append("ISO_GROUP") }
                if c.isolateWebViewData { badges.append("ISO_WEBVIEW") }
                let badgeStr = badges.isEmpty ? "" : " [\(badges.joined(separator: ", "))]"
                if let err = c.accessError {
                    lines.append("  - \(c.name) | folder=\(c.folderName) | keychainGroup=\(c.keychainGroupId) | size=unavailable (\(err))\(badgeStr)")
                } else {
                    let sizes = storageReport.perContainerBytes[c.folderName] ?? (0, 0)
                    lines.append("  - \(c.name) | folder=\(c.folderName) | keychainGroup=\(c.keychainGroupId) | size=\(formatBytes(sizes.total)) (cache=\(formatBytes(sizes.cache)))\(badgeStr)")
                }
            }
        }

        lines.append("- settings:")
        lines.append(contentsOf: snap.settingsLines)

        return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))
    }

    // MARK: - 2. app_update_settings

    @MainActor
    private static func executeAppUpdateSettings(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide either 'bundle_id' or 'name' to update app settings.")
        }
        guard let settingsDict = args["settings"]?.objectValue, !settingsDict.isEmpty else {
            return errorOutcome("Missing or empty required object parameter 'settings'.")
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

        var changes: [String] = []
        var unchanged: [String] = []
        var warnings: [String] = []
        var errors: [String] = []

        for key in settingsDict.keys.sorted() {
            let value = settingsDict[key]!
            let normalizedKey = normalizeSettingKey(key)

            switch normalizedKey {
            case "tweak_folder":
                if app.uiIsShared {
                    errors.append("tweak_folder: cannot change tweak folder on shared apps via settings tool; convert to private or manage in App Settings.")
                    continue
                }
                let before = app.uiTweakFolder ?? "(none)"
                if case .null = value {
                    if app.uiTweakFolder == nil {
                        unchanged.append("tweak_folder: (none)")
                    } else {
                        app.uiTweakFolder = nil
                        changes.append("tweak_folder: \(before) -> (none)")
                    }
                } else if let str = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    if str.isEmpty || str.lowercased() == "none" {
                        if app.uiTweakFolder == nil {
                            unchanged.append("tweak_folder: (none)")
                        } else {
                            app.uiTweakFolder = nil
                            changes.append("tweak_folder: \(before) -> (none)")
                        }
                    } else if !isSafeSingleComponent(str) {
                        errors.append("tweak_folder: invalid folder name '\(str)'.")
                    } else {
                        let folderURL = LCPath.tweakPath.appendingPathComponent(str, isDirectory: true)
                        var isDir: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                            errors.append("tweak_folder: folder '\(str)' does not exist under Tweaks/. Create it first with tweak_manage(action: 'create_folder').")
                            continue
                        }
                        if app.uiTweakFolder == str {
                            unchanged.append("tweak_folder: \(str)")
                        } else {
                            app.uiTweakFolder = str
                            changes.append("tweak_folder: \(before) -> \(str)")
                        }
                    }
                } else {
                    errors.append("tweak_folder: expected string or null.")
                }

            case "dont_inject_tweak_loader":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDontInjectTweakLoader, set: { app.uiDontInjectTweakLoader = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "dont_load_tweak_loader":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDontLoadTweakLoader, set: { app.uiDontLoadTweakLoader = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "export_tweak_symbols_globally":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiExportTweakSymbolsGlobally, set: { app.uiExportTweakSymbolsGlobally = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "dont_sign":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDontSign, set: { app.uiDontSign = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "use_lc_bundle_id", "do_use_lc_bundle_id":
                applyBoolSetting(key: "use_lc_bundle_id", value: value, current: app.uiUseLCBundleId, set: { app.uiUseLCBundleId = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "hide_live_container":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiHideLiveContainer, set: { app.uiHideLiveContainer = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "spoof_sdk_version":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiSpoofSDKVersion, set: { app.uiSpoofSDKVersion = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "fix_file_picker_new":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiFixFilePickerNew, set: { app.uiFixFilePickerNew = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "do_symlink_inbox":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDoSymlinkInbox, set: { app.uiDoSymlinkInbox = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "fix_local_notification":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiFixLocalNotification, set: { app.uiFixLocalNotification = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "fix_background_task_identifiers":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiFixBackgroundTaskIdentifiers, set: { app.uiFixBackgroundTaskIdentifiers = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "is_jit_needed", "jit_needed":
                if app.uiIs32bit {
                    warnings.append("is_jit_needed: ignored for 32-bit apps (JIT is managed automatically).")
                    continue
                }
                applyBoolSetting(key: "is_jit_needed", value: value, current: app.uiIsJITNeeded, set: { app.uiIsJITNeeded = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "helper_processes_support":
                if app.uiIs32bit {
                    warnings.append("helper_processes_support: not applicable to 32-bit apps.")
                    continue
                }
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiHelperProcessesSupport, set: { app.uiHelperProcessesSupport = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "classic_mode":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiClassicMode, set: { app.uiClassicMode = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "debug_mode_enabled":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDebugModeEnabled, set: { app.uiDebugModeEnabled = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "auto_clean_cache_on_launch":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiAutoCleanCacheOnLaunch, set: { app.uiAutoCleanCacheOnLaunch = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)

            case "jit_launch_script_js":
                let resolved: String?
                if case .null = value {
                    resolved = nil
                } else if let str = value.stringValue {
                    resolved = str.isEmpty ? nil : str
                } else {
                    errors.append("jit_launch_script_js: expected string or null.")
                    continue
                }
                let current = (app.jitLaunchScriptJs?.isEmpty == false) ? app.jitLaunchScriptJs : nil
                let beforeDesc = current.map { "set (\($0.count) chars)" } ?? "(none)"
                let afterDesc = resolved.map { "set (\($0.count) chars)" } ?? "(none)"
                if current == resolved {
                    unchanged.append("jit_launch_script_js: \(afterDesc)")
                } else {
                    app.jitLaunchScriptJs = resolved
                    changes.append("jit_launch_script_js: \(beforeDesc) -> \(afterDesc)")
                }

            case "selected_32bit_emulator", "selected_32_bit_emulator", "selected32_bit_emulator":
                let resolved: String
                if case .null = value {
                    resolved = ""
                } else if let str = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    resolved = str
                } else {
                    errors.append("selected_32bit_emulator: expected string or null.")
                    continue
                }
                let beforeDesc = app.uiSelected32BitEmulator.isEmpty ? "(none)" : app.uiSelected32BitEmulator
                let afterDesc = resolved.isEmpty ? "(none)" : resolved
                if app.uiSelected32BitEmulator == resolved {
                    unchanged.append("selected_32bit_emulator: \(afterDesc)")
                } else {
                    app.uiSelected32BitEmulator = resolved
                    changes.append("selected_32bit_emulator: \(beforeDesc) -> \(afterDesc)")
                }

            case "selected_language":
                let resolved: String
                if case .null = value {
                    resolved = ""
                } else if let str = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    resolved = str.lowercased() == "auto" ? "" : str
                } else {
                    errors.append("selected_language: expected string (language code or ''/'auto').")
                    continue
                }
                let before = app.uiSelectedLanguage.isEmpty ? "auto" : app.uiSelectedLanguage
                let after = resolved.isEmpty ? "auto" : resolved
                if app.uiSelectedLanguage == resolved {
                    unchanged.append("selected_language: \(after)")
                } else {
                    app.uiSelectedLanguage = resolved
                    changes.append("selected_language: \(before) -> \(after)")
                }

            case "remark":
                let resolved: String
                if case .null = value {
                    resolved = ""
                } else if let str = value.stringValue {
                    resolved = str
                } else {
                    errors.append("remark: expected string.")
                    continue
                }
                let before = app.uiRemark
                if before == resolved {
                    unchanged.append("remark: '\(resolved)'")
                } else {
                    app.uiRemark = resolved
                    changes.append("remark: '\(before)' -> '\(resolved)'")
                }

            case "orientation_lock":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                    errors.append("orientation_lock: expected 'disabled', 'landscape', or 'portrait'.")
                    continue
                }
                let parsed: LCOrientationLock?
                switch raw {
                case "disabled", "none", "off", "default": parsed = .Disabled
                case "landscape": parsed = .Landscape
                case "portrait": parsed = .Portrait
                default: parsed = nil
                }
                guard let parsed else {
                    errors.append("orientation_lock: invalid value '\(raw)' (allowed: disabled, landscape, portrait).")
                    continue
                }
                let before = orientationLockName(app.uiOrientationLock)
                let after = orientationLockName(parsed)
                if app.uiOrientationLock == parsed {
                    unchanged.append("orientation_lock: \(after)")
                } else {
                    app.uiOrientationLock = parsed
                    changes.append("orientation_lock: \(before) -> \(after)")
                }

            case "multitask_mode", "multitask_specified", "is_multitask_mode_specified", "is_multitask_mode_specificed":
                let parsed: MultitaskSpecified
                if let boolVal = value.boolValue {
                    parsed = boolVal ? .yes : .no
                } else if let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                    switch raw {
                    case "default": parsed = .default
                    case "no", "false", "fullscreen": parsed = .no
                    case "yes", "true", "multitask": parsed = .yes
                    default:
                        errors.append("multitask_mode: invalid value '\(raw)' (allowed: default, no, yes, or boolean).")
                        continue
                    }
                } else {
                    errors.append("multitask_mode: expected 'default', 'no', 'yes', or boolean.")
                    continue
                }
                let before = multitaskSpecifiedName(app.uiIsMultitaskModeSpecificed)
                let after = multitaskSpecifiedName(parsed)
                if app.uiIsMultitaskModeSpecificed == parsed {
                    unchanged.append("multitask_mode: \(after)")
                } else {
                    app.uiIsMultitaskModeSpecificed = parsed
                    changes.append("multitask_mode: \(before) -> \(after)")
                }

            case "is_shared", "is_locked", "is_hidden":
                errors.append("\(key): cannot be mutated directly via app_update_settings (requires biometric auth or app-group file migration in App Settings).")

            default:
                warnings.append("Unknown setting key '\(key)' ignored.")
            }
        }

        if !changes.isEmpty {
            app.appInfo.save()
            LCLaunchCatalogSync.syncFromSharedModel()
        }

        var lines: [String] = []
        if changes.isEmpty {
            lines.append("No settings were changed for '\(app.displayName)' (\(app.bundleIdentifier)).")
        } else {
            lines.append("Updated \(changes.count) setting(s) for '\(app.displayName)' (\(app.bundleIdentifier)):")
            for c in changes {
                lines.append("  - \(c)")
            }
        }
        if !unchanged.isEmpty {
            lines.append("Unchanged (\(unchanged.count)):")
            for u in unchanged { lines.append("  - \(u)") }
        }
        if !warnings.isEmpty {
            lines.append("Warnings:")
            for w in warnings { lines.append("  - \(w)") }
        }
        if !errors.isEmpty {
            lines.append("Errors:")
            for e in errors { lines.append("  - \(e)") }
        }

        return LCAgentToolExecutionOutcome(
            content: lines.joined(separator: "\n"),
            isError: changes.isEmpty && !errors.isEmpty
        )
    }

    // MARK: - 3. run_app

    @MainActor
    private static func executeRunApp(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide either 'bundle_id' or 'name' to launch an installed app.")
        }

        let modeRaw = (args["mode"]?.stringValue ?? "multitask")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let multitaskOverride: Bool?
        switch modeRaw {
        case "", "multitask":
            multitaskOverride = true
        case "fullscreen":
            multitaskOverride = false
        case "default":
            multitaskOverride = nil
        default:
            return errorOutcome("Invalid mode '\(modeRaw)'. Allowed values: 'multitask', 'fullscreen', or 'default'.")
        }

        let containerArg = trimmedArg(args, "container_folder_name")
        let urlStr = trimmedArg(args, "url")
        let forceJIT = args["force_jit"]?.boolValue

        let model = DataManager.shared.model
        guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
        }
        do {
            try await requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }
        if app.isAppRunning {
            return errorOutcome("'\(app.displayName)' is already launching or busy (isAppRunning=true).")
        }

        var resolvedContainerFolder: String? = nil
        if !containerArg.isEmpty {
            guard let matched = matchContainer(in: app.uiContainers, query: containerArg) else {
                let available = app.uiContainers.map { "\($0.name) [\($0.folderName)]" }.joined(separator: ", ")
                return errorOutcome("Container '\(containerArg)' not found on '\(app.displayName)'. Available: \(available.isEmpty ? "(none)" : available)")
            }
            resolvedContainerFolder = matched.folderName
        }

        let classicMode = app.appInfo.defaultClassicMode
        let effectiveMultitask = classicMode == 0 ? (multitaskOverride ?? app.shouldLaunchInMultitaskMode) : false
        let effectiveModeLabel: String
        if classicMode != 0 {
            effectiveModeLabel = "Fullscreen (classicMode=\(classicMode))"
        } else {
            effectiveModeLabel = effectiveMultitask ? "Multitask" : "Fullscreen"
        }

        let wasMultitasking = MultitaskManager.isMultitasking()
        let targetFolderBefore = resolvedContainerFolder ?? app.uiSelectedContainer?.folderName
        let alreadyInMultitask = targetFolderBefore.map { MultitaskManager.isUsing(container: $0) } ?? false
        let alreadyInOtherLC = targetFolderBefore.flatMap { LCSharedUtils.getContainerUsingLCScheme(withFolderName: $0) }
        let hadDelegate = app.delegate != nil
        let isBuiltInSideStore = app.appInfo is BuiltInSideStoreAppInfo
        let prevLastLaunched = app.appInfo.lastLaunched

        progressHandler?("Launching \(app.displayName)…", "\(effectiveModeLabel) mode")

        do {
            try await app.runApp(
                multitask: multitaskOverride,
                containerFolderName: resolvedContainerFolder,
                bundleIdOverride: nil,
                urlStr: urlStr.isEmpty ? nil : urlStr,
                forceJIT: forceJIT
            )
            let activeContainer = resolvedContainerFolder ?? app.uiSelectedContainer?.folderName ?? "(auto)"
            let didUpdateLastLaunched = !isBuiltInSideStore && (app.appInfo.lastLaunched != prevLastLaunched)

            var note: String
            if alreadyInMultitask && (wasMultitasking || effectiveMultitask) {
                note = "Brought existing Multitask window for '\(app.displayName)' (\(app.bundleIdentifier)) to front (container: \(activeContainer))."
            } else if let otherLC = alreadyInOtherLC {
                note = "Handed off '\(app.displayName)' (\(app.bundleIdentifier)) to its already-running instance in \(otherLC) (container: \(activeContainer))."
            } else if wasMultitasking && !effectiveMultitask {
                if didUpdateLastLaunched {
                    note = "Launched '\(app.displayName)' (\(app.bundleIdentifier)) in \(effectiveModeLabel) mode (container: \(activeContainer)) after Multitask confirmation."
                } else if !hadDelegate && !app.uiIsShared {
                    return errorOutcome("Did not launch '\(app.displayName)' in \(effectiveModeLabel) mode while Multitask apps are running: no confirmation prompt delegate is attached. Close running Multitask apps first or pass mode='multitask'.")
                } else if app.uiIsShared {
                    note = "Requested launch of shared app '\(app.displayName)' (\(app.bundleIdentifier)) in \(effectiveModeLabel) mode while Multitask is active (routed to a free LiveContainer if available, or gated by the Multitask confirmation prompt; container: \(activeContainer))."
                } else {
                    return errorOutcome("Did not launch '\(app.displayName)' in \(effectiveModeLabel) mode: other Multitask apps are running and the confirmation prompt was declined or unavailable.")
                }
            } else {
                note = "Launched '\(app.displayName)' (\(app.bundleIdentifier)) in \(effectiveModeLabel) mode (container: \(activeContainer))."
            }

            if classicMode != 0 && multitaskOverride == true {
                note += "\n- note: requested 'multitask' mode was overridden because classicMode=\(classicMode) forces non-multitask launch."
            }
            if !urlStr.isEmpty {
                note += "\n- handoff URL: \(urlStr)"
            }
            if let forceJIT {
                note += "\n- force_jit: \(forceJIT)"
            }
            return LCAgentToolExecutionOutcome(content: note)
        } catch {
            return errorOutcome("Failed to launch '\(app.displayName)': \(error.localizedDescription)")
        }
    }

    // MARK: - 4. list_running_apps

    @MainActor
    private static func executeListRunningApps(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let includeDebug = args["include_debug"]?.boolValue ?? true
        let dockManager = MultitaskDockManager.shared
        let virtualApps = dockManager.apps.filter { $0.view != nil }
        let nativeDict = MultitaskWindowManager.appDict
        let isMultitasking = MultitaskManager.isMultitasking()
        let debugApp = includeDebug ? DataManager.shared.model.activeDebugApp : nil

        var lines: [String] = []
        var seenUUIDs = Set<String>()

        for dockApp in virtualApps {
            seenUUIDs.insert(dockApp.appUUID)
            let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController
            let sceneVC = decoratedVC?.appSceneVC
            let pid = sceneVC?.pid ?? 0
            let running = sceneVC?.isAppRunning ?? false
            let bundleId = sceneVC?.bundleId ?? dockApp.appInfo?.bundleIdentifier() ?? "unknown"
            let dataUUID = sceneVC?.dataUUID ?? dockApp.appUUID
            seenUUIDs.insert(dataUUID)
            let isMaximized = decoratedVC?.isMaximized ?? false
            let isMinimized = (dockApp.view?.isHidden ?? false) || ((dockApp.view?.alpha ?? 1.0) < 0.1)
            let windowState = isMinimized ? "minimized" : (isMaximized ? "maximized" : "floating")
            lines.append("- [virtual] \(dockApp.appName) | bundleId=\(bundleId) | dataUUID=\(dataUUID) | pid=\(pid) | running=\(running) | window=\(windowState)")
        }

        // Fallback: inspect windowHostingView if Multitask dock is disabled/empty while multitasking is active.
        let hostSubviews = dockManager.windowHostingView.subviews
        if virtualApps.isEmpty && isMultitasking {
            for subview in hostSubviews {
                guard let decoratedVC = subview._viewDelegate() as? DecoratedAppSceneViewController,
                      let sceneVC = decoratedVC.appSceneVC,
                      let dataUUID = sceneVC.dataUUID, !dataUUID.isEmpty,
                      seenUUIDs.insert(dataUUID).inserted else {
                    continue
                }
                let title = decoratedVC.title ?? sceneVC.bundleId ?? dataUUID
                let bundleId = sceneVC.bundleId ?? "unknown"
                let isMinimized = subview.isHidden || subview.alpha < 0.1
                let windowState = isMinimized ? "minimized" : (decoratedVC.isMaximized ? "maximized" : "floating")
                lines.append("- [virtual-undocked] \(title) | bundleId=\(bundleId) | dataUUID=\(dataUUID) | pid=\(sceneVC.pid) | running=\(sceneVC.isAppRunning) | window=\(windowState)")
            }
        }

        for (_, info) in nativeDict.sorted(by: { $0.value.displayName.localizedCaseInsensitiveCompare($1.value.displayName) == .orderedAscending }) {
            guard !seenUUIDs.contains(info.dataUUID) else { continue }
            seenUUIDs.insert(info.dataUUID)
            let nativeMatch = findNativeWindowScene(forDataUUID: info.dataUUID)
            let pid = nativeMatch?.viewController?.pid ?? 0
            let running = nativeMatch?.viewController?.isAppRunning ?? false
            lines.append("- [native] \(info.displayName) | bundleId=\(info.bundleId) | dataUUID=\(info.dataUUID) | pid=\(pid) | running=\(running) | window=native_scene")
        }

        let dockNote: String? = (virtualApps.isEmpty && isMultitasking)
            ? "Note: Multitask dock has no virtual window entries while isMultitasking=true (the Multitask dock may be disabled or running in nativeWindow mode; windowHostingView subviews=\(hostSubviews.count))."
            : nil

        if lines.isEmpty {
            var emptyMsg = "No Multitask guest apps are currently running (isMultitasking=\(isMultitasking))."
            if let dockNote { emptyMsg += "\n\(dockNote)" }
            if let debugApp {
                emptyMsg += "\nActive Debug Studio app: \(debugApp.displayName) (\(debugApp.bundleIdentifier))."
            }
            return LCAgentToolExecutionOutcome(content: emptyMsg)
        }

        var header = "Running Multitask guest apps (\(lines.count), isMultitasking=\(isMultitasking)):"
        if let dockNote { header += "\n\(dockNote)" }
        if let debugApp {
            header += "\nActive Debug Studio app: \(debugApp.displayName) (\(debugApp.bundleIdentifier))"
        }
        return LCAgentToolExecutionOutcome(content: header + "\n" + lines.joined(separator: "\n"))
    }

    // MARK: - 5. control_running_app

    @MainActor
    private static func executeControlRunningApp(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let allowed: Set<String> = ["focus", "minimize", "minimize_all", "terminate"]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: focus, minimize, minimize_all, terminate.")
        }

        let dockManager = MultitaskDockManager.shared
        let virtualApps = dockManager.apps.filter { $0.view != nil }

        if action == "minimize_all" {
            let count = virtualApps.count
            dockManager.minimizeAllWindows(except: nil)
            if count == 0 && MultitaskManager.isMultitasking() {
                return LCAgentToolExecutionOutcome(
                    content: "No docked virtual Multitask windows were open to minimize (isMultitasking=true; dock may be disabled or using nativeWindow mode, windowHostingView subviews=\(dockManager.windowHostingView.subviews.count))."
                )
            }
            return LCAgentToolExecutionOutcome(
                content: count == 0
                    ? "No virtual Multitask windows were open to minimize."
                    : "Minimized all \(count) virtual Multitask window(s)."
            )
        }

        let dataUUIDArg = trimmedArg(args, "data_uuid")
        let bundleIdArg = trimmedArg(args, "bundle_id")
        let nameArg = trimmedArg(args, "name")
        guard !dataUUIDArg.isEmpty || !bundleIdArg.isEmpty || !nameArg.isEmpty else {
            return errorOutcome("Provide 'data_uuid', 'bundle_id', or 'name' to target a running app for '\(action)'.")
        }

        // Resolve matching containers from installed app if caller gave bundle_id or name.
        var candidateUUIDs = Set<String>()
        if !dataUUIDArg.isEmpty {
            candidateUUIDs.insert(dataUUIDArg)
        }
        if !bundleIdArg.isEmpty || !nameArg.isEmpty {
            if let app = LCAgentToolRegistry.findInstalledApp(
                in: DataManager.shared.model,
                bundleId: bundleIdArg,
                name: nameArg
            ) {
                for c in app.uiContainers {
                    candidateUUIDs.insert(c.folderName)
                }
            }
        }

        // 1. Try Virtual Window (MultitaskDockManager, strictly excluding view == nil native placeholders)
        let matchedDockApp = virtualApps.first { dockApp in
            if !dataUUIDArg.isEmpty && dockApp.appUUID.caseInsensitiveCompare(dataUUIDArg) == .orderedSame {
                return true
            }
            if candidateUUIDs.contains(dockApp.appUUID) {
                return true
            }
            let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController
            let sceneBundle = decoratedVC?.appSceneVC?.bundleId ?? dockApp.appInfo?.bundleIdentifier() ?? ""
            if !bundleIdArg.isEmpty && (sceneBundle.caseInsensitiveCompare(bundleIdArg) == .orderedSame
                                        || sceneBundle.localizedCaseInsensitiveContains(bundleIdArg)) {
                return true
            }
            if !nameArg.isEmpty && (dockApp.appName.caseInsensitiveCompare(nameArg) == .orderedSame
                                    || dockApp.appName.localizedCaseInsensitiveContains(nameArg)) {
                return true
            }
            return false
        }

        if let dockApp = matchedDockApp {
            let uuid = dockApp.appUUID
            let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController

            switch action {
            case "focus":
                let ok = dockManager.bringMultitaskViewToFront(uuid: uuid)
                return LCAgentToolExecutionOutcome(
                    content: ok
                        ? "Focused virtual Multitask window for '\(dockApp.appName)' (dataUUID=\(uuid))."
                        : "Could not bring '\(dockApp.appName)' (dataUUID=\(uuid)) to front.",
                    isError: !ok
                )

            case "minimize":
                guard let decoratedVC else {
                    return errorOutcome("Could not locate window controller for '\(dockApp.appName)' (dataUUID=\(uuid)).")
                }
                dockApp.view?.layer.removeAllAnimations()
                decoratedVC.minimizeWindow()
                return LCAgentToolExecutionOutcome(
                    content: "Minimized virtual Multitask window for '\(dockApp.appName)' (dataUUID=\(uuid))."
                )

            case "terminate":
                let pid = decoratedVC?.appSceneVC?.pid ?? 0
                if let decoratedVC {
                    let closeSelector = NSSelectorFromString("closeWindow")
                    if decoratedVC.responds(to: closeSelector) {
                        _ = decoratedVC.perform(closeSelector)
                    } else {
                        decoratedVC.appSceneVC?.terminate()
                        dockManager.removeRunningApp(uuid)
                    }
                } else {
                    dockManager.removeRunningApp(uuid)
                }
                return LCAgentToolExecutionOutcome(
                    content: "Terminated virtual Multitask app '\(dockApp.appName)' (dataUUID=\(uuid), pid=\(pid))."
                )

            default:
                break
            }
        }

        // 2. Try Native Window (MultitaskWindowManager)
        let matchedNative = MultitaskWindowManager.appDict.values.first { info in
            if !dataUUIDArg.isEmpty && info.dataUUID.caseInsensitiveCompare(dataUUIDArg) == .orderedSame {
                return true
            }
            if candidateUUIDs.contains(info.dataUUID) {
                return true
            }
            if !bundleIdArg.isEmpty && (info.bundleId.caseInsensitiveCompare(bundleIdArg) == .orderedSame
                                        || info.bundleId.localizedCaseInsensitiveContains(bundleIdArg)) {
                return true
            }
            if !nameArg.isEmpty && (info.displayName.caseInsensitiveCompare(nameArg) == .orderedSame
                                    || info.displayName.localizedCaseInsensitiveContains(nameArg)) {
                return true
            }
            return false
        }

        if let nativeInfo = matchedNative {
            switch action {
            case "focus":
                let ok = MultitaskWindowManager.openExistingAppWindow(dataUUID: nativeInfo.dataUUID)
                return LCAgentToolExecutionOutcome(
                    content: ok
                        ? "Focused native Multitask window for '\(nativeInfo.displayName)' (dataUUID=\(nativeInfo.dataUUID))."
                        : "Failed to focus native window for '\(nativeInfo.displayName)'.",
                    isError: !ok
                )
            case "minimize":
                return errorOutcome("'\(nativeInfo.displayName)' is running in a native iOS/iPadOS scene window; native windows cannot be minimized programmatically via the virtual dock.")
            case "terminate":
                guard let sceneMatch = findNativeWindowScene(forDataUUID: nativeInfo.dataUUID) else {
                    let stillUsing = MultitaskManager.isUsing(container: nativeInfo.dataUUID)
                    let hint = stillUsing ? "Close it from the system App Switcher or retry once initialized." : "It may already be closed."
                    return errorOutcome("Could not locate a connected UIWindowScene for native window '\(nativeInfo.displayName)' (dataUUID=\(nativeInfo.dataUUID)). \(hint)")
                }
                let pid = sceneMatch.viewController?.pid ?? 0
                sceneMatch.viewController?.terminate()
                let targetUUID = nativeInfo.dataUUID
                UIApplication.shared.requestSceneSessionDestruction(sceneMatch.scene.session, options: nil) { error in
                    NSLog("[LC] Failed to destroy native scene for %@: %@", targetUUID, error.localizedDescription)
                }
                return LCAgentToolExecutionOutcome(
                    content: "Terminated and requested closure of native Multitask window for '\(nativeInfo.displayName)' (dataUUID=\(nativeInfo.dataUUID), pid=\(pid))."
                )
            default:
                break
            }
        }

        // 3. Fallback: undocked virtual windows directly attached to windowHostingView
        if virtualApps.isEmpty && MultitaskManager.isMultitasking() {
            for subview in dockManager.windowHostingView.subviews {
                guard let decoratedVC = subview._viewDelegate() as? DecoratedAppSceneViewController,
                      let sceneVC = decoratedVC.appSceneVC,
                      let uuid = sceneVC.dataUUID, !uuid.isEmpty else { continue }
                let sceneBundle = sceneVC.bundleId ?? ""
                let title = decoratedVC.title ?? sceneBundle
                let matched = (!dataUUIDArg.isEmpty && uuid.caseInsensitiveCompare(dataUUIDArg) == .orderedSame)
                    || candidateUUIDs.contains(uuid)
                    || (!bundleIdArg.isEmpty && (sceneBundle.caseInsensitiveCompare(bundleIdArg) == .orderedSame || sceneBundle.localizedCaseInsensitiveContains(bundleIdArg)))
                    || (!nameArg.isEmpty && (title.caseInsensitiveCompare(nameArg) == .orderedSame || title.localizedCaseInsensitiveContains(nameArg)))
                guard matched else { continue }
                switch action {
                case "focus":
                    subview.isHidden = false
                    subview.alpha = 1.0
                    dockManager.windowHostingView.bringSubviewToFront(subview)
                    return LCAgentToolExecutionOutcome(content: "Focused undocked virtual window '\(title)' (dataUUID=\(uuid)).")
                case "minimize":
                    subview.layer.removeAllAnimations()
                    decoratedVC.minimizeWindow()
                    return LCAgentToolExecutionOutcome(content: "Minimized undocked virtual window '\(title)' (dataUUID=\(uuid)).")
                case "terminate":
                    let pid = sceneVC.pid
                    let closeSelector = NSSelectorFromString("closeWindow")
                    if decoratedVC.responds(to: closeSelector) {
                        _ = decoratedVC.perform(closeSelector)
                    } else {
                        sceneVC.terminate()
                        subview.removeFromSuperview()
                    }
                    return LCAgentToolExecutionOutcome(content: "Terminated undocked virtual window '\(title)' (dataUUID=\(uuid), pid=\(pid)).")
                default:
                    break
                }
            }
            return errorOutcome("No running Multitask app matched data_uuid='\(dataUUIDArg)' bundle_id='\(bundleIdArg)' name='\(nameArg)' (note: Multitask dock appears disabled while isMultitasking=true). Call list_running_apps to see active apps.")
        }

        return errorOutcome("No running Multitask app matched data_uuid='\(dataUUIDArg)' bundle_id='\(bundleIdArg)' name='\(nameArg)'. Call list_running_apps to see active apps.")
    }

    // MARK: - 6. install_ipa

    @MainActor
    private static func executeInstallIPA(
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
        let replaceExisting = args["replace_existing"]?.boolValue ?? true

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
                        return options.first(where: { !$0.isReplace }) ?? options.first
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
    private static func executeUninstallApp(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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
    private static func executeResignApp(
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
            let tweakNote: String
            if let folder = app.appInfo.tweakFolder, !folder.isEmpty {
                tweakNote = " + tweak folder '\(folder)' & global tweaks"
            } else if app.appInfo.tweakFolder != nil {
                tweakNote = " + global tweaks"
            } else {
                tweakNote = " (global tweaks not re-signed because no tweak folder is assigned; run tweak_manage(action: 'sign_folder') if needed)"
            }
            return LCAgentToolExecutionOutcome(
                content: "Successfully re-signed '\(app.displayName)' (\(app.bundleIdentifier), force=\(force))\(tweakNote)."
            )
        } catch {
            var hint = ""
            if !LCSharedUtils.isJITLessConfigured() {
                hint = "\nHint: JIT-less signing certificate is not configured (check livecontainer_diagnostics)."
            }
            return errorOutcome("Failed to re-sign '\(displayName)': \(error.localizedDescription)\(hint)")
        }
    }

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

    private static func executeAppListContainers(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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
    private static func executeAppManageContainer(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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

    // MARK: - 11. app_clear_cache

    private struct CacheCleanupAppSnap: Sendable {
        let displayName: String
        let bundlePath: String
        let isBuiltInSideStore: Bool
        let targets: [LCAppContainerTarget]
        let stopAccessCallbacks: [@Sendable () -> Void]
        let skippedExternalCount: Int
    }

    private static func executeAppClearCache(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let scope = trimmedArg(args, "scope").lowercased()
        let resetAutoCleanStats = args["reset_autoclean_stats"]?.boolValue ?? false
        guard ["app", "all_apps", "temp", "host_caches", "icons", "all"].contains(scope) else {
            return errorOutcome("Invalid scope '\(scope)'. Allowed: app, all_apps, temp, host_caches, icons, all.")
        }

        switch scope {
        case "app":
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            guard !bundleId.isEmpty || !name.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'name' when scope='app'.")
            }

            let prep: ToolResolution<(LCAppModel, CacheCleanupAppSnap)> = await MainActor.run {
                let model = DataManager.shared.model
                guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                    return .failure(appNotFoundOutcome(model: model, bundleId: bundleId, name: name))
                }
                guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                    return .failure(errorOutcome("Cannot locate app bundle path for '\(app.displayName)'."))
                }
                let isBuiltIn = app.appInfo is BuiltInSideStoreAppInfo
                var targets: [LCAppContainerTarget] = []
                var stops: [@Sendable () -> Void] = []
                var skippedExternal = 0
                for c in app.uiContainers {
                    if !c.folderName.isEmpty,
                       (MultitaskManager.isUsing(container: c.folderName)
                        || LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName) != nil) {
                        continue
                    }
                    if let access = try? resolveAccessibleContainerURL(c) {
                        targets.append(LCAppContainerTarget(url: access.url, needsSecurityScope: false))
                        stops.append(access.stopAccess)
                    } else if c.storageBookMark != nil {
                        skippedExternal += 1
                    }
                }
                return .success((app, CacheCleanupAppSnap(
                    displayName: app.displayName,
                    bundlePath: bundlePath,
                    isBuiltInSideStore: isBuiltIn,
                    targets: targets,
                    stopAccessCallbacks: stops,
                    skippedExternalCount: skippedExternal
                )))
            }

            let app: LCAppModel
            let snap: CacheCleanupAppSnap
            switch prep {
            case .success(let pair):
                app = pair.0
                snap = pair.1
            case .failure(let err):
                return err
            }
            defer {
                for stop in snap.stopAccessCallbacks { stop() }
            }

            await MainActor.run {
                progressHandler?("Clearing cache…", snap.displayName)
            }
            do {
                let result = try await lcRunOffMain {
                    try lcClearAppCacheAndTemp(bundlePath: snap.bundlePath, containerTargets: snap.targets)
                }

                await MainActor.run {
                    app.appInfo.clearIconCache()
                    if !snap.isBuiltInSideStore {
                        if resetAutoCleanStats {
                            app.appInfo.resetAutoCleanStats()
                        } else if result.removedBytes > 0 {
                            app.appInfo.recordAutoClean(withBytesSaved: result.removedBytes)
                        }
                    }
                }
                var notes: [String] = []
                if snap.skippedExternalCount > 0 {
                    notes.append("skipped \(snap.skippedExternalCount) unavailable external container(s)")
                }
                if resetAutoCleanStats && !snap.isBuiltInSideStore {
                    notes.append("auto-clean stats reset")
                }
                let noteSuffix = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
                return LCAgentToolExecutionOutcome(
                    content: result.removedItemCount > 0
                        ? "Cleared \(result.removedItemCount) cache/temp item(s) for '\(snap.displayName)', freed \(formatBytes(result.removedBytes)) (\(formatMB(result.removedBytes)))\(noteSuffix)."
                        : "No clearable cache or temp files were found for '\(snap.displayName)'\(noteSuffix)."
                )
            } catch {
                return errorOutcome("Failed to clear cache for '\(snap.displayName)': \(error.localizedDescription)")
            }

        case "icons":
            let iconApps: [(app: LCAppModel, bundlePath: String?, isBuiltIn: Bool)] = await MainActor.run {
                let model = DataManager.shared.model
                var seen = Set<ObjectIdentifier>()
                var pool = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
                if UserDefaults.sideStoreExist() {
                    pool.append(LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared))
                }
                var result: [(LCAppModel, String?, Bool)] = []
                for app in pool where seen.insert(ObjectIdentifier(app)).inserted {
                    result.append((app, app.appInfo.bundlePath(), app.appInfo is BuiltInSideStoreAppInfo))
                }
                return result
            }
            let includeSideStore = UserDefaults.sideStoreExist()
            let bundlePaths = iconApps.compactMap(\.bundlePath)
            let (beforeBytes, sideStoreResult): (Int64, LCCacheCleanupResult) = await Task.detached(priority: .userInitiated) {
                var estimated: Int64 = 0
                for bp in bundlePaths {
                    let bundleURL = URL(fileURLWithPath: bp, isDirectory: true)
                    estimated += (try? lcCalculateItemSize(at: bundleURL.appendingPathComponent("LCAppIconLight.png"))) ?? 0
                    estimated += (try? lcCalculateItemSize(at: bundleURL.appendingPathComponent("LCAppIconDark.png"))) ?? 0
                }
                var sideStoreRemoved = LCCacheCleanupResult.empty
                if includeSideStore {
                    let sideStoreIconDir = LCPath.docPath
                        .appendingPathComponent("SideStore/Library/Caches/BuiltInSideStoreIconCache", isDirectory: true)
                    sideStoreRemoved = Self.clearDirectoryChildrenSafely(at: sideStoreIconDir, skipNames: [])
                }
                return (estimated, sideStoreRemoved)
            }.value

            await MainActor.run {
                for entry in iconApps {
                    entry.app.appInfo.clearIconCache()
                    if resetAutoCleanStats && !entry.isBuiltIn {
                        entry.app.appInfo.resetAutoCleanStats()
                    }
                }
            }
            let freed = beforeBytes + sideStoreResult.removedBytes
            let statsNote = resetAutoCleanStats ? " (auto-clean stats reset)" : ""
            return LCAgentToolExecutionOutcome(
                content: "Cleared icon caches for \(iconApps.count) app(s), freed ~\(formatBytes(freed))\(statsNote)."
            )

        case "host_caches":
            let hasNonCompletedDownloads: Bool = await MainActor.run {
                LCDownloadManager.shared.items.contains { $0.state != .completed }
            }
            await MainActor.run {
                progressHandler?("Clearing host caches…", "LiveContainer Library/Caches")
            }
            let (result, skippedDownloads) = await Task.detached(priority: .userInitiated) {
                Self.clearHostCachesDirectorySafely(skipDownloads: hasNonCompletedDownloads)
            }.value
            let dlNote = skippedDownloads ? " (preserved LCDownloads due to incomplete download item(s))" : ""
            return LCAgentToolExecutionOutcome(
                content: result.removedItemCount > 0
                    ? "Cleared \(result.removedItemCount) host cache item(s), freed \(formatBytes(result.removedBytes)) (\(formatMB(result.removedBytes)))\(dlNote)."
                    : "Host Library/Caches is already clean\(dlNote)."
            )

        case "all_apps", "all":
            let (appPairs, hasNonCompletedDownloads, activeContainers): ([(LCAppModel, CacheCleanupAppSnap)], Bool, Set<String>) = await MainActor.run {
                let model = DataManager.shared.model
                var seen = Set<ObjectIdentifier>()
                var pool = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
                if UserDefaults.sideStoreExist() {
                    pool.append(LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared))
                }
                var pairs: [(LCAppModel, CacheCleanupAppSnap)] = []
                let runningContainers = collectActiveContainerFolderNames()

                for app in pool where seen.insert(ObjectIdentifier(app)).inserted {
                    guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else { continue }
                    let isBuiltIn = app.appInfo is BuiltInSideStoreAppInfo
                    var targets: [LCAppContainerTarget] = []
                    var stops: [@Sendable () -> Void] = []
                    var skippedExternal = 0
                    for c in app.uiContainers {
                        if !c.folderName.isEmpty && runningContainers.contains(c.folderName) {
                            continue
                        }
                        if let access = try? resolveAccessibleContainerURL(c) {
                            targets.append(LCAppContainerTarget(url: access.url, needsSecurityScope: false))
                            stops.append(access.stopAccess)
                        } else if c.storageBookMark != nil {
                            skippedExternal += 1
                        }
                    }
                    pairs.append((app, CacheCleanupAppSnap(
                        displayName: app.displayName,
                        bundlePath: bundlePath,
                        isBuiltInSideStore: isBuiltIn,
                        targets: targets,
                        stopAccessCallbacks: stops,
                        skippedExternalCount: skippedExternal
                    )))
                }
                let incompleteDownloads = LCDownloadManager.shared.items.contains { $0.state != .completed }
                return (pairs, incompleteDownloads, runningContainers)
            }
            defer {
                for (_, snap) in appPairs {
                    for stop in snap.stopAccessCallbacks { stop() }
                }
            }

            var totalItems = 0
            var totalBytes: Int64 = 0
            var cleanedApps = 0
            var totalSkippedExternal = 0

            for (index, pair) in appPairs.enumerated() {
                let (app, snap) = pair
                totalSkippedExternal += snap.skippedExternalCount
                await MainActor.run {
                    progressHandler?("Clearing app caches…", "\(index + 1)/\(appPairs.count) · \(snap.displayName)")
                }
                if let res = try? await lcRunOffMain({
                    try lcClearAppCacheAndTemp(bundlePath: snap.bundlePath, containerTargets: snap.targets)
                }) {
                    totalItems += res.removedItemCount
                    totalBytes += res.removedBytes
                    if res.removedItemCount > 0 { cleanedApps += 1 }
                    await MainActor.run {
                        app.appInfo.clearIconCache()
                        if !snap.isBuiltInSideStore {
                            if resetAutoCleanStats {
                                app.appInfo.resetAutoCleanStats()
                            } else if res.removedBytes > 0 {
                                app.appInfo.recordAutoClean(withBytesSaved: res.removedBytes)
                            }
                        }
                    }
                }
            }

            var hostSummary = ""
            if scope == "all" {
                await MainActor.run {
                    progressHandler?("Clearing LiveContainer caches & tmp…", "Scanning temporary and cache directories")
                }
                let hostCleanup = await Task.detached(priority: .userInitiated) {
                    let tmpCleanup = Self.clearHostTempDirectorySafely(skipContainers: activeContainers)
                    let (cacheCleanup, skippedDownloads) = Self.clearHostCachesDirectorySafely(skipDownloads: hasNonCompletedDownloads)
                    return (
                        items: tmpCleanup.removedItemCount + cacheCleanup.removedItemCount,
                        bytes: tmpCleanup.removedBytes + cacheCleanup.removedBytes,
                        skippedDownloads: skippedDownloads
                    )
                }.value

                totalItems += hostCleanup.items
                totalBytes += hostCleanup.bytes
                let dlNote = hostCleanup.skippedDownloads ? "; preserved LCDownloads" : ""
                hostSummary = " (including host Caches & tmp: \(hostCleanup.items) item(s), \(formatBytes(hostCleanup.bytes))\(dlNote))"
            }

            var extraNotes: [String] = []
            if totalSkippedExternal > 0 {
                extraNotes.append("skipped \(totalSkippedExternal) unavailable external container(s)")
            }
            if resetAutoCleanStats {
                extraNotes.append("auto-clean stats reset")
            }
            let extraSuffix = extraNotes.isEmpty ? "" : " [\(extraNotes.joined(separator: "; "))]"

            return LCAgentToolExecutionOutcome(
                content: "Cache cleanup (\(scope)) complete across \(appPairs.count) app(s) (\(cleanedApps) had clearable data): removed \(totalItems) item(s), freed \(formatBytes(totalBytes)) (\(formatMB(totalBytes)))\(hostSummary)\(extraSuffix)."
            )

        case "temp":
            let activeContainers: Set<String> = await MainActor.run {
                collectActiveContainerFolderNames()
            }
            await MainActor.run {
                progressHandler?("Clearing temporary files…", "LiveContainer tmp/")
            }
            let result = await Task.detached(priority: .userInitiated) {
                Self.clearHostTempDirectorySafely(skipContainers: activeContainers)
            }.value

            return LCAgentToolExecutionOutcome(
                content: result.removedItemCount > 0 || result.removedBytes > 0
                    ? "Cleared \(result.removedItemCount) temporary item(s) (preserving active guest tmp & active LCStaging sessions), freed \(formatBytes(result.removedBytes)) (\(formatMB(result.removedBytes)))."
                    : "Temporary directory is already clean (0 items removed; active guest tmp & active LCStaging sessions preserved)."
            )

        default:
            return errorOutcome("Unsupported cache scope '\(scope)'.")
        }
    }

    // MARK: - 12. app_write_data_file

    private static func executeAppWriteDataFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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

    private static func executeAppDeleteDataFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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

    // MARK: - 14. tweaks_list

    private static func executeTweaksList(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let folderArg = trimmedArg(args, "folder")
        let includeShared = args["include_shared"]?.boolValue ?? false
        if !folderArg.isEmpty && !isSafeSingleComponent(folderArg) {
            return errorOutcome("Invalid tweak folder name '\(folderArg)'.")
        }

        let assignedAppsByFolder: [String: [String]] = await MainActor.run {
            var map: [String: [String]] = [:]
            let model = DataManager.shared.model
            let apps = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
            for app in apps {
                if let folder = app.uiTweakFolder, !folder.isEmpty {
                    map[folder, default: []].append("\(app.displayName) (\(app.bundleIdentifier))")
                }
            }
            return map
        }

        let output: ToolResolution<String> = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var lines: [String] = []
            var privateFound = true

            if folderArg.isEmpty {
                let baseURL = LCPath.tweakPath
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: baseURL.path, isDirectory: &isDir), isDir.boolValue {
                    lines.append("LiveContainer Tweaks (Global root: Tweaks/):")
                    Self.appendTweakDirectoryListing(at: baseURL, assignedAppsByFolder: assignedAppsByFolder, to: &lines)
                } else {
                    lines.append("Tweaks directory is currently empty (no private tweaks installed yet).")
                }
            } else {
                let enabledURL = LCPath.tweakPath.appendingPathComponent(folderArg, isDirectory: true)
                let disabledURL = LCPath.tweakPath.appendingPathComponent(folderArg + Self.disabledSuffix, isDirectory: true)
                let baseURL: URL?
                if fm.fileExists(atPath: enabledURL.path) {
                    baseURL = enabledURL
                } else if fm.fileExists(atPath: disabledURL.path) {
                    baseURL = disabledURL
                } else {
                    baseURL = nil
                }
                if let baseURL {
                    let assigned = assignedAppsByFolder[folderArg] ?? []
                    let assignedText = assigned.isEmpty ? "none" : assigned.joined(separator: ", ")
                    lines.append("Tweak Folder 'Tweaks/\(baseURL.lastPathComponent)/' (assigned apps: \(assignedText)):")
                    Self.appendTweakDirectoryListing(at: baseURL, assignedAppsByFolder: assignedAppsByFolder, to: &lines)
                } else {
                    privateFound = false
                }
            }

            if includeShared {
                let privRoot = LCPath.tweakPath.standardizedFileURL.path
                let sharedRoot = LCPath.lcGroupTweakPath.standardizedFileURL.path
                let sharedPrefix = sharedRoot.hasSuffix("/") ? sharedRoot : sharedRoot + "/"
                if privRoot == sharedRoot {
                    if !privateFound {
                        return .failure(Self.errorOutcome("Tweak folder '\(folderArg)' was not found in Tweaks/."))
                    }
                    lines.append("")
                    lines.append("Shared App Group Tweaks: (same path as private Tweaks/ — no separate App Group)")
                } else {
                    let discovered = LCTweakDependencyResolver.discoverLiveContainerTweaks(
                        appTweakFolder: folderArg.isEmpty ? nil : folderArg
                    )
                    let sharedSections = discovered.filter { section in
                        let path = section.folderPath
                        let isUnderShared = (path == sharedRoot || path.hasPrefix(sharedPrefix))
                        guard isUnderShared else { return false }
                        if !folderArg.isEmpty {
                            return section.isAppFolder
                                || URL(fileURLWithPath: path).lastPathComponent.caseInsensitiveCompare(folderArg) == .orderedSame
                        }
                        return true
                    }
                    if !privateFound && sharedSections.isEmpty {
                        return .failure(Self.errorOutcome("Tweak folder '\(folderArg)' was not found in private or shared Tweaks/."))
                    }
                    if !lines.isEmpty { lines.append("") }
                    lines.append("Shared App Group Tweaks (\(sharedSections.count) section(s)):")
                    if sharedSections.isEmpty {
                        lines.append("  (none)")
                    } else {
                        for section in sharedSections {
                            lines.append("  Section: \(section.title) (\(section.urls.count) item(s))")
                            for itemURL in section.urls {
                                let rawName = itemURL.lastPathComponent
                                let isEnabled = !rawName.hasSuffix(Self.disabledSuffix)
                                let displayName = isEnabled ? rawName : String(rawName.dropLast(Self.disabledSuffix.count))
                                let isFramework = displayName.lowercased().hasSuffix(".framework")
                                let isDylib = displayName.lowercased().hasSuffix(".dylib")
                                let size = (try? lcCalculateItemSize(at: itemURL)) ?? 0
                                let kindTag = isFramework ? "FRAMEWORK" : (isDylib ? "DYLIB" : "FILE")
                                let sig = (isDylib || isFramework) ? " | signed=\(Self.signatureSummary(for: itemURL, isFramework: isFramework))" : ""
                                lines.append("    - [SHARED \(kindTag)] \(displayName) | enabled=\(isEnabled) | size=\(Self.formatBytes(size))\(sig)")
                            }
                        }
                    }
                }
            } else if !privateFound {
                return .failure(Self.errorOutcome("Tweak folder '\(folderArg)' was not found in Tweaks/."))
            }

            return .success(lines.joined(separator: "\n"))
        }.value

        switch output {
        case .success(let text):
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(text))
        case .failure(let err):
            return err
        }
    }

    // MARK: - 15. tweak_manage

    @MainActor
    private static func executeTweakManage(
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
        try? fm.createDirectory(at: LCPath.tweakPath, withIntermediateDirectories: true)

        switch action {
        case "create_folder":
            let targetName = folderArg.isEmpty ? nameArg : folderArg
            guard !targetName.isEmpty, isSafeSingleComponent(targetName) else {
                return errorOutcome("Provide a valid single-component 'folder' name for create_folder.")
            }
            guard !protectedTweakNames.contains(targetName.lowercased()) else {
                return errorOutcome("Cannot use protected name '\(targetName)'.")
            }
            let dest = LCPath.tweakPath.appendingPathComponent(targetName, isDirectory: true)
            if fm.fileExists(atPath: dest.path) {
                return LCAgentToolExecutionOutcome(content: "Tweak folder '\(targetName)' already exists.")
            }
            do {
                try fm.createDirectory(at: dest, withIntermediateDirectories: false)
                syncTweakFoldersAndNotify()
                return LCAgentToolExecutionOutcome(content: "Created tweak folder 'Tweaks/\(targetName)/'.")
            } catch {
                return errorOutcome("Failed to create tweak folder '\(targetName)': \(error.localizedDescription)")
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
                return errorOutcome("Cannot assign a private tweak folder to shared app '\(app.displayName)'. Convert to private or manage in App Settings.")
            }

            if folderArg.isEmpty || folderArg.lowercased() == "none" {
                let prev = app.uiTweakFolder ?? "(none)"
                app.uiTweakFolder = nil
                app.appInfo.save()
                syncTweakFoldersAndNotify()
                return LCAgentToolExecutionOutcome(
                    content: "Cleared tweak folder assignment on '\(app.displayName)' (was: \(prev))."
                )
            }

            guard isSafeSingleComponent(folderArg) else {
                return errorOutcome("Invalid tweak folder name '\(folderArg)'.")
            }
            let folderURL = LCPath.tweakPath.appendingPathComponent(folderArg, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                return errorOutcome("Tweak folder '\(folderArg)' does not exist under Tweaks/. Create it first with tweak_manage(action: 'create_folder').")
            }

            let prev = app.uiTweakFolder ?? "(none)"
            app.uiTweakFolder = folderArg
            app.appInfo.save()
            syncTweakFoldersAndNotify()
            return LCAgentToolExecutionOutcome(
                content: "Assigned tweak folder '\(folderArg)' to '\(app.displayName)' (\(app.bundleIdentifier)) (was: \(prev))."
            )

        case "enable", "disable":
            let wantEnabled = (action == "enable")
            guard let target = resolveTweakTargetURL(folder: folderArg, name: nameArg) else {
                return errorOutcome("Could not locate tweak item/folder matching folder='\(folderArg)' name='\(nameArg)'.")
            }
            let baseName = target.displayName
            if protectedTweakNames.contains(baseName.lowercased()) {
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
                syncTweakFoldersAndNotify()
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
                targetURL = LCPath.tweakPath
                label = "Tweaks/ (global)"
            } else {
                guard isSafeSingleComponent(folderArg) else {
                    return errorOutcome("Invalid tweak folder name '\(folderArg)'.")
                }
                targetURL = LCPath.tweakPath.appendingPathComponent(folderArg, isDirectory: true)
                label = "Tweaks/\(folderArg)/"
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir), isDir.boolValue else {
                return errorOutcome("Tweak folder '\(label)' does not exist.")
            }
            guard LCUtils.certificateData() != nil && LCSharedUtils.certificatePassword() != nil else {
                return errorOutcome("Cannot sign tweaks: JIT-less signing certificate data or password is missing.")
            }

            progressHandler?("Signing tweaks…", label)
            do {
                try await LCUtils.signTweaks(tweakFolderUrl: targetURL, force: true) { progress in
                    let pct = Int((min(max(progress.fractionCompleted, 0), 1) * 100).rounded())
                    Task { @MainActor in
                        progressHandler?("Signing tweaks…", "\(pct)% · \(label)")
                    }
                }
                NotificationCenter.default.post(name: LCTweakInstallService.tweaksNotificationName, object: nil)
                return LCAgentToolExecutionOutcome(content: "Signed all eligible .dylib/.framework binaries in '\(label)'.")
            } catch {
                return errorOutcome("Failed to sign tweaks in '\(label)': \(error.localizedDescription)")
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
                return errorOutcome("Local tweak artifact does not exist at '\(rawPath)'.")
            }

            let destFolder: URL
            let destLabel: String
            if folderArg.isEmpty {
                destFolder = LCPath.tweakPath
                destLabel = "Tweaks/ (global)"
            } else {
                guard isSafeSingleComponent(folderArg) else {
                    return errorOutcome("Invalid destination tweak folder '\(folderArg)'.")
                }
                destFolder = LCPath.tweakPath.appendingPathComponent(folderArg, isDirectory: true)
                try? fm.createDirectory(at: destFolder, withIntermediateDirectories: true)
                destLabel = "Tweaks/\(folderArg)/"
            }

            progressHandler?("Installing tweak…", sourceURL.lastPathComponent)
            do {
                let result = try await LCTweakInstallService.installDownloadedTweak(
                    at: sourceURL,
                    resolvedFileName: sourceURL.lastPathComponent,
                    destinationFolder: destFolder,
                    progressHandler: { prog in
                        let pct = Int((min(max(prog.fraction, 0), 1) * 100).rounded())
                        let status = prog.status
                        Task { @MainActor in
                            progressHandler?("Installing tweak…", "\(pct)% · \(status)")
                        }
                    }
                )
                syncTweakFoldersAndNotify()
                var lines: [String] = [
                    "Installed local tweak into '\(destLabel)':",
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
                return errorOutcome("Failed to install local tweak '\(sourceURL.lastPathComponent)': \(error.localizedDescription)")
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
                    return errorOutcome("Tweak artifact does not exist at '\(rawPath)'.")
                }
            } else {
                guard let target = resolveTweakTargetURL(folder: folderArg, name: nameArg) else {
                    return errorOutcome("Provide 'path' or valid 'folder'/'name' for tweak_manage(action: 'inspect').")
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
                    let report = LCTweakMachOInspector.inspectBinary(at: sourceURL, siblingKeys: siblingNames)
                    let size = (try? lcCalculateItemSize(at: sourceURL)) ?? 0
                    let sig = Self.signatureSummary(for: sourceURL, isFramework: isFramework)
                    var lines: [String] = [
                        "Tweak Inspection: \(displayLabel)",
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
                let queued = try await LCTweakDependencyResolver.inspectTweakFile(at: sourceURL, sourceLabel: displayLabel)
                var lines: [String] = [
                    "Tweak Package Inspection: \(queued.displayName)",
                    "- kind: \(queued.kind.badgeText) | payloads=\(queued.payloadCount) | size=\(formatBytes(queued.fileSize))",
                    "- arm64_ios_valid: \(queued.hasValidArm64Slice) | needs_ellekit: \(queued.needsElleKit)"
                ]
                if !queued.unresolvedDependencies.isEmpty {
                    lines.append("- unresolved_deps (\(queued.unresolvedDependencies.count)): \(queued.unresolvedDependencies.prefix(20).joined(separator: ", "))")
                }
                return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))
            } catch {
                return errorOutcome("Failed to inspect tweak '\(displayLabel)': \(error.localizedDescription)")
            }

        case "rename":
            guard let target = resolveTweakTargetURL(folder: folderArg, name: nameArg) else {
                return errorOutcome("Could not locate tweak item/folder matching folder='\(folderArg)' name='\(nameArg)'.")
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
            if protectedTweakNames.contains(target.displayName.lowercased()) || protectedTweakNames.contains(cleanNewBase.lowercased()) {
                return errorOutcome("Refusing to rename protected LiveContainer tweak file.")
            }
            let newFileName = target.isEnabled ? cleanNewBase : (cleanNewBase + disabledSuffix)
            let newURL = target.parentURL.appendingPathComponent(newFileName)
            guard newURL.standardizedFileURL != target.actualURL.standardizedFileURL else {
                return LCAgentToolExecutionOutcome(content: "'\(target.displayName)' already has that name.")
            }
            guard !fm.fileExists(atPath: newURL.path) else {
                return errorOutcome("Destination '\(newFileName)' already exists in '\(target.parentURL.lastPathComponent)/'.")
            }
            let isTopDir = isTopLevelTweakDirectory(target, fileManager: fm)
            do {
                try fm.moveItem(at: target.actualURL, to: newURL)
                if isTopDir {
                    let model = DataManager.shared.model
                    for app in model.apps + model.hiddenApps where app.uiTweakFolder == target.displayName {
                        app.uiTweakFolder = cleanNewBase
                        app.appInfo.save()
                    }
                }
                syncTweakFoldersAndNotify()
                return LCAgentToolExecutionOutcome(
                    content: "Renamed '\(target.actualURL.lastPathComponent)' -> '\(newFileName)' in '\(target.parentURL.lastPathComponent)/'."
                )
            } catch {
                return errorOutcome("Failed to rename '\(target.displayName)': \(error.localizedDescription)")
            }

        case "move", "copy":
            let isMove = (action == "move")
            guard let target = resolveTweakTargetURL(folder: folderArg, name: nameArg) else {
                return errorOutcome("Could not locate tweak item/folder matching folder='\(folderArg)' name='\(nameArg)'.")
            }
            if isMove && protectedTweakNames.contains(target.displayName.lowercased()) {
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
                destFolderURL = LCPath.tweakPath
                destLabel = "Tweaks/ (global)"
            } else {
                guard isSafeSingleComponent(destArg) else {
                    return errorOutcome("Invalid 'destination_folder' '\(destArg)'.")
                }
                let candidate = LCPath.tweakPath.appendingPathComponent(destArg, isDirectory: true)
                var destIsDir: ObjCBool = false
                guard fm.fileExists(atPath: candidate.path, isDirectory: &destIsDir), destIsDir.boolValue else {
                    return errorOutcome("Destination folder 'Tweaks/\(destArg)/' does not exist. Create it first with create_folder.")
                }
                destFolderURL = candidate
                destLabel = "Tweaks/\(destArg)/"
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
                let wasTopDir = isTopLevelTweakDirectory(target, fileManager: fm)
                do {
                    try fm.moveItem(at: target.actualURL, to: destURL)
                    if wasTopDir && destDirStd != LCPath.tweakPath.standardizedFileURL.path {
                        let model = DataManager.shared.model
                        for app in model.apps + model.hiddenApps where app.uiTweakFolder == target.displayName {
                            app.uiTweakFolder = nil
                            app.appInfo.save()
                        }
                    }
                    syncTweakFoldersAndNotify()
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
                    syncTweakFoldersAndNotify()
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
                destFolderURL = LCPath.tweakPath
                destLabel = "Tweaks/ (global)"
            } else {
                guard isSafeSingleComponent(destArg) else {
                    return errorOutcome("Invalid 'destination_folder' '\(destArg)'.")
                }
                destFolderURL = LCPath.tweakPath.appendingPathComponent(destArg, isDirectory: true)
                destLabel = "Tweaks/\(destArg)/"
            }

            let requestedItems: [String] = (args["items"]?.arrayValue ?? [])
                .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let appDisplayName = app.displayName

            progressHandler?("Extracting tweaks…", appDisplayName)
            do {
                let copiedURLs: [URL] = try await lcRunOffMain {
                    let allExportable = try lcListExportableBinaries(bundlePath: bundlePath).filter {
                        !Self.protectedTweakNames.contains($0.url.lastPathComponent.lowercased())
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

                let patchWarnings = try await LCTweakInstallService.patchAndSignCopiedTweaks(at: copiedURLs, in: destFolderURL)
                syncTweakFoldersAndNotify()
                var lines: [String] = [
                    "Extracted \(copiedURLs.count) item(s) from '\(appDisplayName)' into '\(destLabel)':",
                    "- items: \(copiedURLs.map(\.lastPathComponent).joined(separator: ", "))"
                ]
                if !patchWarnings.isEmpty {
                    lines.append("- warnings: \(patchWarnings.joined(separator: "; "))")
                }
                return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))
            } catch {
                return errorOutcome("Failed to extract tweaks from '\(appDisplayName)': \(error.localizedDescription)")
            }

        case "delete":
            guard confirm else {
                return errorOutcome("Safety guard: tweak_manage(action: 'delete') permanently deletes tweaks/folders. Confirm with ask_user first and pass confirm=true.")
            }
            guard let target = resolveTweakTargetURL(folder: folderArg, name: nameArg) else {
                return errorOutcome("Could not locate tweak item/folder matching folder='\(folderArg)' name='\(nameArg)'.")
            }
            if protectedTweakNames.contains(target.displayName.lowercased()) {
                return errorOutcome("Refusing to delete protected LiveContainer file '\(target.displayName)'.")
            }
            let isDeletingTopFolder = isTopLevelTweakDirectory(target, fileManager: fm)

            do {
                try fm.removeItem(at: target.actualURL)
                if isDeletingTopFolder {
                    let model = DataManager.shared.model
                    for app in model.apps + model.hiddenApps where app.uiTweakFolder == target.displayName {
                        app.uiTweakFolder = nil
                        app.appInfo.save()
                    }
                }
                syncTweakFoldersAndNotify()
                return LCAgentToolExecutionOutcome(
                    content: "Deleted '\(target.actualURL.lastPathComponent)' from '\(target.parentURL.lastPathComponent)/'."
                )
            } catch {
                return errorOutcome("Failed to delete '\(target.displayName)': \(error.localizedDescription)")
            }

        default:
            return errorOutcome("Unsupported tweak action '\(action)'.")
        }
    }

    // MARK: - 16. sources_manage

    @MainActor
    private static func executeSourcesManage(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let allowed: Set<String> = [
            "list", "search", "updates", "versions", "install_version",
            "ignore_update", "unignore_update", "refresh", "add", "remove"
        ]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: \(allowed.sorted().joined(separator: ", ")).")
        }

        let vm = AltStoreSourcesViewModel.shared
        let wantRefresh = args["refresh"]?.boolValue ?? false
        if action == "updates" {
            await vm.ensureSourcesLoaded(refreshIfNeeded: true)
        } else if action == "refresh" {
            await vm.ensureSourcesLoaded(refreshIfNeeded: false)
        } else {
            await vm.ensureSourcesLoaded(refreshIfNeeded: wantRefresh)
        }

        switch action {
        case "list":
            if vm.sources.isEmpty {
                return LCAgentToolExecutionOutcome(content: "No AltStore/SideStore sources are configured yet. Use sources_manage(action: 'add', url: '...') to add one.")
            }
            var lines: [String] = ["Configured AltStore/SideStore sources (\(vm.sources.count)):"]
            for item in vm.sources {
                let appCount = item.source?.apps.count ?? 0
                let status: String
                if item.isLoading {
                    status = "loading"
                } else if let err = item.error {
                    status = "error: \(err)"
                } else if item.source != nil {
                    status = "\(appCount) app(s)"
                } else {
                    status = "not loaded (call action='refresh')"
                }
                lines.append("- \(item.displayName) | url=\(item.url.absoluteString) | status=\(status)")
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))

        case "search":
            let query = trimmedArg(args, "query")
            guard !query.isEmpty else {
                return errorOutcome("Missing required parameter 'query' for sources_manage(action: 'search').")
            }
            var hits: [String] = []
            for item in vm.sources {
                guard let source = item.source else { continue }
                for app in source.apps {
                    let matched = app.name.localizedCaseInsensitiveContains(query)
                        || app.bundleIdentifier.localizedCaseInsensitiveContains(query)
                        || (app.developerName?.localizedCaseInsensitiveContains(query) ?? false)
                        || (app.subtitle?.localizedCaseInsensitiveContains(query) ?? false)
                        || (app.description?.localizedCaseInsensitiveContains(query) ?? false)
                    guard matched else { continue }
                    let ver = app.latestVersion?.version ?? "?"
                    let sizeStr = app.latestVersion?.size.map { formatBytes($0) } ?? "?"
                    let dlURL = app.latestVersion?.downloadURL.absoluteString ?? "(no download URL)"
                    let dev = app.developerName.map { " by \($0)" } ?? ""
                    hits.append("- \(app.name)\(dev) | bundleId=\(app.bundleIdentifier) | v\(ver) (\(sizeStr)) | source=\(item.displayName) | downloadURL=\(dlURL)")
                    if hits.count >= 50 { break }
                }
                if hits.count >= 50 { break }
            }
            if hits.isEmpty {
                let unloaded = vm.sources.filter { $0.source == nil }.count
                let hint = unloaded > 0 ? " (\(unloaded) source(s) not yet loaded; try refresh=true or action='refresh')." : "."
                return LCAgentToolExecutionOutcome(
                    content: "No apps matched '\(query)' across \(vm.sources.count) source(s)\(hint)"
                )
            }
            return LCAgentToolExecutionOutcome(
                content: LCAgentToolRegistry.truncateOutput("Source search results for '\(query)' (\(hits.count)):\n" + hits.joined(separator: "\n"))
            )

        case "updates":
            vm.recomputeAvailableUpdates()
            if vm.sources.isEmpty {
                return LCAgentToolExecutionOutcome(content: "No AltStore/SideStore sources are configured.")
            }
            let loadedCount = vm.sources.filter { $0.source != nil }.count
            let loadingCount = vm.sources.filter { $0.isLoading }.count
            let failedSources = vm.sources.filter { $0.error != nil }
            let failedCount = failedSources.count
            let updates = vm.availableUpdates

            if loadedCount == 0 {
                var lines: [String] = [
                    "Unable to check for updates: 0 of \(vm.sources.count) configured source(s) loaded (\(loadingCount) loading, \(failedCount) failed)."
                ]
                for item in failedSources {
                    lines.append("  - \(item.displayName): \(item.error ?? "unknown error")")
                }
                return errorOutcome(lines.joined(separator: "\n"))
            }

            var lines: [String]
            if updates.isEmpty {
                lines = ["All installed apps are up to date across \(loadedCount) loaded source(s) (of \(vm.sources.count) configured)."]
            } else {
                lines = ["Available app updates (\(updates.count)) across \(loadedCount) loaded source(s):"]
                for u in updates {
                    lines.append("- \(u.installedApp.displayName) (\(u.sourceApp.bundleIdentifier)): \(u.currentDisplayVersion) -> \(u.latestDisplayVersion) | source=\(u.sourceName) | downloadURL=\(u.latestVersion.downloadURL.absoluteString)")
                }
            }
            if failedCount > 0 || loadingCount > 0 {
                lines.append("Note: \(failedCount) source(s) failed, \(loadingCount) still loading.")
                for item in failedSources {
                    lines.append("  - \(item.displayName): \(item.error ?? "unknown error")")
                }
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))

        case "versions":
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            let urlArg = trimmedArg(args, "url")
            let model = DataManager.shared.model
            let installedApp = (!bundleId.isEmpty || !name.isEmpty)
                ? LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name)
                : nil
            let groups: [LCAppVersionGroup]
            let targetLabel: String
            if let installedApp {
                groups = vm.versionGroups(for: installedApp)
                targetLabel = "\(installedApp.displayName) (\(installedApp.bundleIdentifier), installed=\(installedApp.appInfo.lcInstalledDisplayVersion))"
            } else if !bundleId.isEmpty {
                groups = vm.versionGroups(
                    forBundleId: bundleId,
                    preferredSourceURL: validateHTTPURL(urlArg),
                    installedApp: nil
                )
                targetLabel = bundleId
            } else {
                return errorOutcome("Provide 'bundle_id' (or an installed app 'name') for sources_manage(action: 'versions').")
            }

            if groups.isEmpty {
                let unloaded = vm.sources.filter { $0.source == nil }.count
                let hint = unloaded > 0 ? " (\(unloaded) source(s) not loaded; try refresh=true)." : "."
                return LCAgentToolExecutionOutcome(content: "No catalog versions found for \(targetLabel)\(hint)")
            }

            var lines: [String] = ["Available versions for \(targetLabel) (\(groups.count)):"]
            if let ignored = installedApp?.appInfo.ignoredUpdateVersion, !ignored.isEmpty {
                lines.append("- ignoredUpdateVersion: \(LCVersionComparator.formatIgnoredUpdateKey(ignored))")
            }
            for group in groups.prefix(60) {
                var flags: [String] = [group.relation.rawValue]
                if group.isBeta { flags.append("beta") }
                if group.isIgnoredUpdate { flags.append("ignored") }
                let sizeStr = group.bestSize.map { formatBytes($0) } ?? "?"
                let dateStr = group.bestReleaseDate.map { formatDate($0) } ?? "?"
                let sourcesList = group.offers.map { $0.sourceName }.joined(separator: ", ")
                lines.append("- \(group.displayVersion) [\(flags.joined(separator: ", "))] | size=\(sizeStr) | date=\(dateStr) | sources=[\(sourcesList)]")
            }
            if groups.count > 60 {
                lines.append("… (\(groups.count - 60) more version(s))")
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))

        case "install_version":
            guard DataManager.shared.model.multiLCStatus != 2 else {
                return errorOutcome("Cannot install app versions from a secondary LiveContainer.")
            }
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            let versionArg = trimmedArg(args, "version")
            let buildArg = trimmedArg(args, "build_version")
            let sourceFilter = trimmedArg(args, "url")
            let shouldIgnoreUpdate = args["ignore_update"]?.boolValue ?? false
            let confirm = args["confirm"]?.boolValue ?? false

            guard !versionArg.isEmpty else {
                return errorOutcome("Missing required parameter 'version' for sources_manage(action: 'install_version').")
            }
            let model = DataManager.shared.model
            let installedApp = (!bundleId.isEmpty || !name.isEmpty)
                ? LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name)
                : nil
            let groups: [LCAppVersionGroup]
            if let installedApp {
                groups = vm.versionGroups(for: installedApp)
            } else if !bundleId.isEmpty {
                groups = vm.versionGroups(forBundleId: bundleId, preferredSourceURL: validateHTTPURL(sourceFilter), installedApp: nil)
            } else {
                return errorOutcome("Provide 'bundle_id' (or an installed app 'name') for sources_manage(action: 'install_version').")
            }

            let normalizedTargetVer = LCVersionComparator.normalizeVersion(versionArg)
            let normalizedTargetBuild = LCVersionComparator.normalizeBuild(buildArg.isEmpty ? nil : buildArg)
            guard let matchedGroup = groups.first(where: { group in
                let verMatch = group.version.caseInsensitiveCompare(versionArg) == .orderedSame
                    || LCVersionComparator.normalizeVersion(group.version).caseInsensitiveCompare(normalizedTargetVer) == .orderedSame
                guard verMatch else { return false }
                if let normalizedTargetBuild {
                    let gBuild = LCVersionComparator.normalizeBuild(group.buildVersion)
                    return gBuild?.caseInsensitiveCompare(normalizedTargetBuild) == .orderedSame
                }
                return true
            }) else {
                let sample = groups.prefix(10).map(\.displayVersion).joined(separator: ", ")
                return errorOutcome("Version '\(versionArg)'\(buildArg.isEmpty ? "" : " (\(buildArg))") was not found. Available: \(sample.isEmpty ? "(none)" : sample)")
            }

            let offer: LCSourceVersionOffer
            if !sourceFilter.isEmpty {
                let normalizedSource = vm.normalizeSourceURL(from: sourceFilter)
                guard let matchedOffer = matchedGroup.offers.first(where: { o in
                    (normalizedSource != nil && o.sourceURL.absoluteString.caseInsensitiveCompare(normalizedSource!.absoluteString) == .orderedSame)
                        || o.sourceURL.absoluteString.caseInsensitiveCompare(sourceFilter) == .orderedSame
                        || o.sourceName.caseInsensitiveCompare(sourceFilter) == .orderedSame
                }) else {
                    let availSources = matchedGroup.offers.map { "\($0.sourceName) (\($0.sourceURL.absoluteString))" }.joined(separator: ", ")
                    return errorOutcome("Version \(matchedGroup.displayVersion) is not offered by source '\(sourceFilter)'. Available sources: \(availSources)")
                }
                offer = matchedOffer
            } else {
                offer = matchedGroup.primaryOffer
            }

            if matchedGroup.relation == .downgrade && !confirm {
                let currentVer = installedApp?.appInfo.lcInstalledDisplayVersion ?? "installed"
                return errorOutcome("Safety guard: installing \(offer.displayVersion) is a downgrade from \(currentVer). Confirm with ask_user first and pass confirm=true.")
            }

            let ignoreKey: String? = shouldIgnoreUpdate
                ? groups.first(where: { $0.relation == .update })?.updateKey
                : nil
            vm.enqueueVersionInstall(offer, targetApp: installedApp, ignoreUpdateKeyAfterInstall: ignoreKey)
            let ignoreNote = ignoreKey.map { " (will ignore updates up to \(LCVersionComparator.formatIgnoredUpdateKey($0)) after install)" } ?? ""
            return LCAgentToolExecutionOutcome(
                content: "Enqueued \(matchedGroup.relation.rawValue) for '\(installedApp?.displayName ?? offer.sourceAppName)' (\(offer.bundleIdentifier)) -> \(offer.displayVersion) from '\(offer.sourceName)'\(ignoreNote)."
            )

        case "ignore_update":
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            guard !bundleId.isEmpty || !name.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'name' for sources_manage(action: 'ignore_update').")
            }
            let model = DataManager.shared.model
            guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
            }
            vm.recomputeAvailableUpdates()
            if let candidate = vm.updateCandidate(for: app) {
                vm.ignoreUpdate(candidate)
                return LCAgentToolExecutionOutcome(
                    content: "Ignored updates for '\(app.displayName)' up to \(candidate.latestDisplayVersion)."
                )
            }
            let versionArg = trimmedArg(args, "version")
            if !versionArg.isEmpty {
                let buildArg = trimmedArg(args, "build_version")
                let key = LCVersionComparator.updateKey(version: versionArg, build: buildArg.isEmpty ? nil : buildArg)
                app.appInfo.ignoredUpdateVersion = key
                app.appInfo.save()
                vm.recomputeAvailableUpdates()
                return LCAgentToolExecutionOutcome(
                    content: "Ignored updates for '\(app.displayName)' up to \(LCVersionComparator.formatIgnoredUpdateKey(key))."
                )
            }
            return errorOutcome("No active update candidate found for '\(app.displayName)'. Pass refresh=true or specify an explicit 'version'.")

        case "unignore_update":
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            guard !bundleId.isEmpty || !name.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'name' for sources_manage(action: 'unignore_update').")
            }
            let model = DataManager.shared.model
            guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
            }
            guard let prev = app.appInfo.ignoredUpdateVersion, !prev.isEmpty else {
                return LCAgentToolExecutionOutcome(content: "'\(app.displayName)' does not currently have an ignored update version.")
            }
            vm.unignoreUpdate(for: app)
            return LCAgentToolExecutionOutcome(
                content: "Cleared ignored update version for '\(app.displayName)' (was: \(LCVersionComparator.formatIgnoredUpdateKey(prev)))."
            )

        case "refresh":
            let rawURL = trimmedArg(args, "url")
            if !rawURL.isEmpty {
                progressHandler?("Refreshing source…", rawURL)
                let found = await vm.refreshSource(url: rawURL)
                guard found else {
                    return errorOutcome("No configured source matched '\(rawURL)'. Call sources_manage(action: 'list') to see configured sources.")
                }
                let normalized = vm.normalizeSourceURL(from: rawURL)
                let item = vm.sources.first(where: { s in
                    (normalized != nil && s.url.absoluteString.caseInsensitiveCompare(normalized!.absoluteString) == .orderedSame)
                        || s.url.absoluteString.caseInsensitiveCompare(rawURL) == .orderedSame
                        || s.displayName.caseInsensitiveCompare(rawURL) == .orderedSame
                })
                if let item {
                    let status = item.error.map { "error: \($0)" } ?? "\(item.source?.apps.count ?? 0) app(s)"
                    return LCAgentToolExecutionOutcome(
                        content: "Refreshed source '\(item.displayName)' (\(item.url.absoluteString)) — \(status); \(vm.availableUpdates.count) update(s) available.",
                        isError: item.error != nil
                    )
                }
                return LCAgentToolExecutionOutcome(content: "Refreshed source '\(rawURL)'; \(vm.availableUpdates.count) update(s) available.")
            }

            progressHandler?("Refreshing sources…", "\(vm.sources.count) source(s)")
            await vm.refreshAllSources()
            let loadedCount = vm.sources.filter { $0.source != nil }.count
            let failedSources = vm.sources.filter { $0.error != nil }
            var msg = "Refreshed \(vm.sources.count) source(s): \(loadedCount) loaded, \(failedSources.count) failed, \(vm.availableUpdates.count) update(s) available."
            for item in failedSources {
                msg += "\n  - \(item.displayName): \(item.error ?? "unknown error")"
            }
            return LCAgentToolExecutionOutcome(content: msg)

        case "add":
            let rawURL = trimmedArg(args, "url")
            guard !rawURL.isEmpty else {
                return errorOutcome("Missing required parameter 'url' for sources_manage(action: 'add').")
            }
            guard !rawURL.hasPrefix("/"), let validatedURL = validateHTTPURL(rawURL) else {
                return errorOutcome("Invalid source URL '\(rawURL)'. Only http:// and https:// URLs with a valid host are allowed (file:// and local paths are rejected).")
            }
            progressHandler?("Adding source…", validatedURL.absoluteString)
            if let errorMessage = await vm.addSource(from: validatedURL.absoluteString) {
                return errorOutcome("Failed to add source '\(validatedURL.absoluteString)': \(errorMessage)")
            }
            let normalizedURL = vm.normalizeSourceURL(from: validatedURL.absoluteString) ?? validatedURL
            if let added = vm.sources.first(where: { $0.url.absoluteString.caseInsensitiveCompare(normalizedURL.absoluteString) == .orderedSame }) {
                let appCount = added.source?.apps.count ?? 0
                let errSuffix = added.error.map { " (fetch warning: \($0))" } ?? ""
                return LCAgentToolExecutionOutcome(
                    content: "Added source '\(added.displayName)' (\(added.url.absoluteString)) — \(appCount) app(s)\(errSuffix)."
                )
            }
            return LCAgentToolExecutionOutcome(content: "Added source '\(normalizedURL.absoluteString)'.")

        case "remove":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Safety guard: sources_manage(action: 'remove') removes a configured source and its cache. Confirm with ask_user first and pass confirm=true.")
            }
            let rawURL = trimmedArg(args, "url")
            guard !rawURL.isEmpty else {
                return errorOutcome("Missing required parameter 'url' for sources_manage(action: 'remove').")
            }
            let normalized = vm.normalizeSourceURL(from: rawURL)
            let target: AltStoreSourcesViewModel.SourceItem?
            let exactURLMatches = vm.sources.filter { item in
                item.url.absoluteString.caseInsensitiveCompare(rawURL) == .orderedSame
                    || (normalized != nil && item.url.absoluteString.caseInsensitiveCompare(normalized!.absoluteString) == .orderedSame)
            }
            if exactURLMatches.count == 1 {
                target = exactURLMatches[0]
            } else {
                let exactNameMatches = vm.sources.filter {
                    $0.displayName.caseInsensitiveCompare(rawURL) == .orderedSame
                }
                if exactNameMatches.count == 1 {
                    target = exactNameMatches[0]
                } else if exactNameMatches.count > 1 {
                    let list = exactNameMatches.map { "\($0.displayName) (\($0.url.absoluteString))" }.joined(separator: ", ")
                    return errorOutcome("Ambiguous source name '\(rawURL)' matched \(exactNameMatches.count) sources: \(list). Pass the exact source URL.")
                } else {
                    guard rawURL.count >= 3 else {
                        return errorOutcome("Source query '\(rawURL)' is too short/broad. Pass the exact source URL or name.")
                    }
                    let substringMatches = vm.sources.filter {
                        $0.url.absoluteString.localizedCaseInsensitiveContains(rawURL)
                            || $0.displayName.localizedCaseInsensitiveContains(rawURL)
                    }
                    if substringMatches.count == 1 {
                        target = substringMatches[0]
                    } else if substringMatches.count > 1 {
                        let list = substringMatches.map { "\($0.displayName) (\($0.url.absoluteString))" }.joined(separator: ", ")
                        return errorOutcome("Ambiguous source query '\(rawURL)' matched \(substringMatches.count) sources: \(list). Pass the exact source URL.")
                    } else {
                        target = nil
                    }
                }
            }

            guard let target else {
                return errorOutcome("No configured source matched '\(rawURL)'. Call sources_manage(action: 'list') to see configured sources.")
            }
            let removedName = target.displayName
            let removedURL = target.url.absoluteString
            await vm.removeSourceAndWait(target)
            return LCAgentToolExecutionOutcome(content: "Removed source '\(removedName)' (\(removedURL)).")

        default:
            return errorOutcome("Unsupported sources action '\(action)'.")
        }
    }

    // MARK: - 17. downloads_manage

    @MainActor
    private static func executeDownloadsManage(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let allowed: Set<String> = [
            "list", "download_ipa", "download_tweak", "update_app", "update_all",
            "pause", "resume", "cancel", "retry", "clear_completed"
        ]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: \(allowed.sorted().joined(separator: ", ")).")
        }

        let dm = LCDownloadManager.shared

        switch action {
        case "list":
            if dm.items.isEmpty {
                return LCAgentToolExecutionOutcome(content: "Download queue is empty.")
            }
            var lines: [String] = ["Download queue (\(dm.items.count) item(s), active=\(dm.activeCount)):"]
            for item in dm.items {
                let kindLabel: String
                switch item.kind {
                case .ipa(_, let ver, _, let targetId, _):
                    let verPart = ver.map { " v\($0)" } ?? ""
                    let targetPart = targetId.map { " target=\($0)" } ?? ""
                    kindLabel = "IPA\(verPart)\(targetPart)"
                case .tweak(let destPath):
                    kindLabel = "Tweak -> \(URL(fileURLWithPath: destPath).lastPathComponent)"
                }
                let pct = Int((min(max(item.progress, 0), 1) * 100).rounded())
                lines.append("- id=\(item.id.uuidString) | \(item.displayName) | \(kindLabel) | \(pct)% | state=\(downloadStateName(item.state)) (\(item.statusText)) | url=\(item.url.absoluteString)")
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))

        case "download_ipa":
            guard DataManager.shared.model.multiLCStatus != 2 else {
                return errorOutcome("Cannot download/install IPAs from a secondary LiveContainer.")
            }
            let rawURL = trimmedArg(args, "url")
            if rawURL.lowercased().hasPrefix("itms-services://") {
                return errorOutcome("itms-services:// manifest URLs are not supported directly by LCDownloadManager; resolve the direct http:// or https:// IPA URL first (or install from LiveContainer's App List URL prompt).")
            }
            guard let url = validateHTTPURL(rawURL) else {
                return errorOutcome("Provide a valid http:// or https:// 'url' for download_ipa.")
            }
            let displayName = trimmedArg(args, "display_name")
            let bundleId = trimmedArg(args, "bundle_id")
            let rawSourceURL = trimmedArg(args, "source_url")
            var validatedSourceURL: String? = nil
            if !rawSourceURL.isEmpty {
                guard let parsedSource = validateHTTPURL(rawSourceURL) else {
                    return errorOutcome("Invalid 'source_url' '\(rawSourceURL)'. Expected an http:// or https:// URL.")
                }
                validatedSourceURL = parsedSource.absoluteString
            }
            let versionArg = trimmedArg(args, "version")
            let buildVersionArg = trimmedArg(args, "build_version")

            var targetBundleId: String? = bundleId.isEmpty ? nil : bundleId
            var targetRelPath: String? = nil
            if !bundleId.isEmpty,
               let existing = LCAgentToolRegistry.findInstalledApp(in: DataManager.shared.model, bundleId: bundleId, name: "") {
                targetBundleId = existing.bundleIdentifier
                targetRelPath = existing.appInfo.relativeBundlePath
            }

            let resolvedName = displayName.isEmpty ? url.deletingPathExtension().lastPathComponent : displayName
            let item = dm.enqueueAppDownload(
                url: url,
                displayName: resolvedName,
                sourceURL: validatedSourceURL,
                version: versionArg.isEmpty ? nil : versionArg,
                buildVersion: buildVersionArg.isEmpty ? nil : buildVersionArg,
                targetAppBundleId: targetBundleId,
                targetRelativePath: targetRelPath
            )
            return LCAgentToolExecutionOutcome(
                content: "Enqueued IPA download '\(item.displayName)' (task_id=\(item.id.uuidString), url=\(url.absoluteString))."
            )

        case "download_tweak":
            let rawURL = trimmedArg(args, "url")
            guard let url = validateHTTPURL(rawURL) else {
                return errorOutcome("Provide a valid http:// or https:// 'url' for download_tweak.")
            }
            let displayName = trimmedArg(args, "display_name")
            let tweakFolder = trimmedArg(args, "tweak_folder")
            let destFolder: URL
            if tweakFolder.isEmpty {
                destFolder = LCPath.tweakPath
            } else {
                guard isSafeSingleComponent(tweakFolder) else {
                    return errorOutcome("Invalid tweak_folder '\(tweakFolder)'.")
                }
                destFolder = LCPath.tweakPath.appendingPathComponent(tweakFolder, isDirectory: true)
                try? FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)
            }
            let item = dm.enqueueTweakDownload(
                url: url,
                displayName: displayName.isEmpty ? nil : displayName,
                destinationFolder: destFolder
            )
            return LCAgentToolExecutionOutcome(
                content: "Enqueued tweak download '\(item.displayName)' -> '\(destFolder.lastPathComponent)/' (task_id=\(item.id.uuidString))."
            )

        case "update_app":
            guard DataManager.shared.model.multiLCStatus != 2 else {
                return errorOutcome("Cannot update apps from a secondary LiveContainer.")
            }
            let bundleId = trimmedArg(args, "bundle_id")
            let displayName = trimmedArg(args, "display_name")
            guard !bundleId.isEmpty || !displayName.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'display_name' for update_app.")
            }
            let vm = AltStoreSourcesViewModel.shared
            await vm.ensureSourcesLoaded(refreshIfNeeded: true)
            vm.recomputeAvailableUpdates()

            guard let candidate = vm.availableUpdates.first(where: { u in
                (!bundleId.isEmpty && (u.sourceApp.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame
                                       || u.installedApp.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame))
                    || (!displayName.isEmpty && u.installedApp.displayName.localizedCaseInsensitiveContains(displayName))
            }) else {
                let failedNote = (vm.sources.allSatisfy { $0.source == nil } && !vm.sources.isEmpty)
                    ? " (0 of \(vm.sources.count) source(s) loaded; check sources_manage(action: 'list'))."
                    : ". Call sources_manage(action: 'refresh') or sources_manage(action: 'updates')."
                return errorOutcome("No available source update found matching bundle_id='\(bundleId)' display_name='\(displayName)'\(failedNote)")
            }
            vm.enqueueUpdate(candidate)
            return LCAgentToolExecutionOutcome(
                content: "Enqueued update for '\(candidate.installedApp.displayName)' (\(candidate.sourceApp.bundleIdentifier)): \(candidate.currentDisplayVersion) -> \(candidate.latestDisplayVersion) from '\(candidate.sourceName)'."
            )

        case "update_all":
            guard DataManager.shared.model.multiLCStatus != 2 else {
                return errorOutcome("Cannot update apps from a secondary LiveContainer.")
            }
            let vm = AltStoreSourcesViewModel.shared
            await vm.ensureSourcesLoaded(refreshIfNeeded: true)
            vm.recomputeAvailableUpdates()
            if !vm.sources.isEmpty && vm.sources.allSatisfy({ $0.source == nil }) {
                let failedCount = vm.sources.filter { $0.error != nil }.count
                return errorOutcome("Unable to check for updates: 0 of \(vm.sources.count) source(s) loaded (\(failedCount) failed).")
            }
            let count = vm.availableUpdates.count
            guard count > 0 else {
                return LCAgentToolExecutionOutcome(content: "No app updates are currently available to enqueue.")
            }
            let names = vm.availableUpdates.map { "\($0.installedApp.displayName) (\($0.latestDisplayVersion))" }
            vm.enqueueUpdateAll()
            return LCAgentToolExecutionOutcome(
                content: "Enqueued \(count) app update(s): \(names.joined(separator: ", "))."
            )

        case "pause", "resume", "cancel", "retry":
            let taskIdArg = trimmedArg(args, "task_id")
            let displayNameArg = trimmedArg(args, "display_name")
            guard !taskIdArg.isEmpty || !displayNameArg.isEmpty else {
                return errorOutcome("Provide 'task_id' (or 'display_name') for download action '\(action)'.")
            }
            guard let item = dm.items.first(where: { item in
                if !taskIdArg.isEmpty && item.id.uuidString.lowercased().hasPrefix(taskIdArg.lowercased()) {
                    return true
                }
                if !displayNameArg.isEmpty && item.displayName.localizedCaseInsensitiveContains(displayNameArg) {
                    return true
                }
                return false
            }) else {
                return errorOutcome("No download task matched task_id='\(taskIdArg)' display_name='\(displayNameArg)'. Call downloads_manage(action: 'list').")
            }

            switch action {
            case "pause":
                dm.pause(item)
                return LCAgentToolExecutionOutcome(content: "Paused download '\(item.displayName)' (\(item.id.uuidString)).")
            case "resume":
                dm.resume(item)
                return LCAgentToolExecutionOutcome(content: "Resumed download '\(item.displayName)' (\(item.id.uuidString)).")
            case "cancel":
                if case .installing = item.state {
                    return errorOutcome("Cannot cancel '\(item.displayName)' while installation is actively writing to disk.")
                }
                dm.cancel(item)
                return LCAgentToolExecutionOutcome(content: "Cancelled download '\(item.displayName)' (\(item.id.uuidString)).")
            case "retry":
                dm.retry(item)
                return LCAgentToolExecutionOutcome(content: "Retrying download '\(item.displayName)' (\(item.id.uuidString)).")
            default:
                return errorOutcome("Unsupported action '\(action)'.")
            }

        case "clear_completed":
            let before = dm.items.count
            dm.clearCompleted()
            let removed = max(0, before - dm.items.count)
            return LCAgentToolExecutionOutcome(content: "Cleared \(removed) finished download item(s) from the queue.")

        default:
            return errorOutcome("Unsupported downloads action '\(action)'.")
        }
    }

    // MARK: - 18. livecontainer_diagnostics

    @MainActor
    private static func executeDiagnostics(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let validateCert = args["validate_cert"]?.boolValue ?? false
        let testJITLess = args["test_jitless"]?.boolValue ?? false
        let includeEntitlements = args["include_entitlements"]?.boolValue ?? false
        let includeStorage = args["include_storage"]?.boolValue ?? true

        let model = DataManager.shared.model
        let versionInfo = LCUtils.getVersionInfo() ?? "unknown"
        let hostBundleId = Bundle.main.bundleIdentifier ?? "unknown"
        let storeName = LCUtils.getStoreName()
        let appScheme = LCUtils.appUrlScheme() ?? "unknown"
        let appGroupID = LCSharedUtils.appGroupID() ?? "(none)"
        let appGroupAccessible = LCSharedUtils.appGroupPath() != nil
        let teamId = LCSharedUtils.teamIdentifier() ?? "(none)"
        let jitLessConfigured = LCSharedUtils.isJITLessConfigured()
        let hasCertData = LCUtils.certificateData() != nil
        let hasCertPassword = LCSharedUtils.certificatePassword() != nil
        let certLastUpdated = LCUtils.appGroupUserDefault.object(forKey: "LCCertificateUpdateDate") as? Date
        let txmRequired = LCUtils.isTXMScriptRequired()
        let lc2Installed = LCUtils.isAppSchemeInstalled("livecontainer2")
        let lc3Installed = LCUtils.isAppSchemeInstalled("livecontainer3")
        let multitaskModeRaw = LCUtils.appGroupUserDefault.integer(forKey: "LCMultitaskMode")
        let multitaskModeStr = (MultitaskMode(rawValue: multitaskModeRaw) ?? .virtualWindow) == .nativeWindow
            ? "nativeWindow"
            : "virtualWindow"
        let launchInMultitaskDefault = UserDefaults.standard.bool(forKey: "LCLaunchInMultitaskMode")
        let dockManager = MultitaskDockManager.shared
        let virtualApps = dockManager.apps.filter { $0.view != nil }
        let virtualUUIDs = Set(virtualApps.map(\.appUUID))
        let virtualCount = virtualApps.count
        let nativeCount = MultitaskWindowManager.appDict.values.filter { !virtualUUIDs.contains($0.dataUUID) }.count
        let isMultitasking = MultitaskManager.isMultitasking()
        let activeDownloads = LCDownloadManager.shared.activeCount

        var multitaskLine = "- multitask: mode=\(multitaskModeStr), default_launch_multitask=\(launchInMultitaskDefault), is_multitasking=\(isMultitasking), virtual_windows=\(virtualCount), native_windows=\(nativeCount)"
        if virtualCount == 0 && isMultitasking {
            multitaskLine += " (dock may be disabled or in nativeWindow mode; windowHostingView subviews=\(dockManager.windowHostingView.subviews.count))"
        }

        var lines: [String] = [
            "LiveContainer Diagnostics:",
            "- version: \(versionInfo)",
            "- host_bundle_id: \(hostBundleId) | scheme: \(appScheme) | instance: \(model.multiLCStatus == 2 ? "secondary" : "primary")",
            "- installed_schemes: livecontainer2=\(lc2Installed), livecontainer3=\(lc3Installed)",
            "- store: \(storeName) | team_id: \(teamId) | app_group: \(appGroupID) | app_group_accessible=\(appGroupAccessible)",
            "- signing_jitless: configured=\(jitLessConfigured), has_cert_data=\(hasCertData), has_cert_password=\(hasCertPassword), cert_last_updated=\(certLastUpdated.map { formatDate($0) } ?? "unknown"), txm_script_required=\(txmRequired)",
            multitaskLine,
            "- apps: visible=\(model.apps.count), hidden=\(model.hiddenApps.count) (unlocked=\(model.isHiddenAppUnlocked)), arm32_emulators=\(model.arm32EmuApps.count)",
            "- tweaks: folders=\(model.tweakFolderNames.count) | active_downloads=\(activeDownloads)",
            "- debug_studio: \(model.activeDebugApp.map { "\($0.displayName) (\($0.bundleIdentifier))" } ?? "closed")"
        ]

        if validateCert {
            if !hasCertData {
                lines.append("- certificate_validation: SKIPPED (no certificate data imported)")
            } else {
                progressHandler?("Running diagnostics…", "Validating signing certificate…")
                let (status, expDate, ou, certErr): (Int32, Date?, String?, String?) = await Self.runCallbackWithTimeout(
                    seconds: 15,
                    fallback: { reason in (Int32(2), nil, nil, reason) }
                ) { finish in
                    LCUtils.validateCertificate { status, date, orgUnit, error in
                        finish((status, date, orgUnit, error))
                    }
                }
                let statusLabel: String
                switch status {
                case 0: statusLabel = "VALID"
                case 1: statusLabel = "REVOKED"
                default: statusLabel = "ERROR/UNKNOWN (\(status))"
                }
                var certLine = "- certificate_validation: status=\(statusLabel)"
                if let expDate { certLine += ", expires=\(formatDate(expDate))" }
                if let ou, !ou.isEmpty { certLine += ", org_unit=\(ou)" }
                if let certErr, !certErr.isEmpty { certLine += ", error=\(certErr)" }
                lines.append(certLine)
            }
        }

        if testJITLess {
            if !hasCertData {
                lines.append("- jitless_test: SKIPPED (no certificate data imported)")
            } else {
                progressHandler?("Running diagnostics…", "Testing JIT-less signing setup…")
                let (ok, errMsg): (Bool, String?) = await Self.runCallbackWithTimeout(
                    seconds: 20,
                    fallback: { reason in (false, reason) }
                ) { finish in
                    LCUtils.validateJITLessSetup { success, error in
                        finish((success, error?.localizedDescription))
                    }
                }
                if ok {
                    lines.append("- jitless_test: PASS")
                } else {
                    lines.append("- jitless_test: FAIL (\(errMsg ?? "unknown error"))")
                }
            }
        }

        if includeEntitlements {
            let hostExecPath = Bundle.main.executablePath
            let liveProcessExecPath = Bundle.main.builtInPlugInsURL?
                .appendingPathComponent("LiveProcess.appex/LiveProcess").path
            let (hostXML, lpXML): (String, String) = await Task.detached(priority: .userInitiated) {
                let host: String
                if let hostExecPath, let xml = getExecutableEntitlementXML(hostExecPath), !xml.isEmpty {
                    host = xml
                } else {
                    host = "(unavailable)"
                }
                let lp: String
                if let liveProcessExecPath, FileManager.default.fileExists(atPath: liveProcessExecPath) {
                    if let xml = getExecutableEntitlementXML(liveProcessExecPath), !xml.isEmpty {
                        lp = xml
                    } else {
                        lp = "(unavailable)"
                    }
                } else {
                    lp = "(LiveProcess.appex not installed)"
                }
                return (host, lp)
            }.value
            lines.append("")
            lines.append("Host Entitlements:")
            lines.append(hostXML)
            lines.append("")
            lines.append("LiveProcess.appex Entitlements:")
            lines.append(lpXML)
        }

        if includeStorage {
            progressHandler?("Running diagnostics…", "Calculating storage breakdown…")
            let storageModel = LCStorageManagementModel()
            await storageModel.refresh(apps: model.apps, hiddenApps: model.hiddenApps)
            if let breakdown = storageModel.breakdown {
                lines.append("")
                lines.append("Storage Breakdown:")
                lines.append("- total: \(formatBytes(breakdown.totalSize))")
                lines.append("- app_bundles: \(formatBytes(breakdown.appBundleSize))")
                lines.append("- app_containers: \(formatBytes(breakdown.containersSize))")
                lines.append("- app_groups: \(formatBytes(breakdown.appGroupSize))")
                lines.append("- tweaks: \(formatBytes(breakdown.tweaksSize))")
                lines.append("- binary_dumps: \(formatBytes(breakdown.dumpsSize))")
                lines.append("- temporary_files: \(formatBytes(breakdown.temporaryFilesSize))")
                lines.append("- other_and_library: \(formatBytes(breakdown.otherSize))")
                if !breakdown.appItems.isEmpty {
                    lines.append("Top Apps by Storage:")
                    for item in breakdown.appItems.prefix(10) {
                        lines.append("  - \(item.appModel.displayName) (\(item.appModel.bundleIdentifier)): total=\(formatBytes(item.totalSize)) (bundle=\(formatBytes(item.bundleSize ?? 0)), data=\(formatBytes(item.containersSize)))")
                    }
                }
            } else if let err = storageModel.errorInfo {
                lines.append("- storage_error: \(err)")
            }
        }

        return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))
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
    private static func collectActiveContainerFolderNames() -> Set<String> {
        var running = Set<String>()
        for a in DataManager.shared.model.apps + DataManager.shared.model.hiddenApps {
            for c in a.uiContainers {
                guard !c.folderName.isEmpty else { continue }
                if MultitaskManager.isUsing(container: c.folderName)
                    || LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName) != nil {
                    running.insert(c.folderName)
                }
            }
        }
        return running
    }

    private static func clearHostTempDirectorySafely(skipContainers: Set<String>) -> LCCacheCleanupResult {
        let fm = FileManager.default
        let stagingDirURL = LCPackageStagingManager.stagingBaseDirectoryURL(fileManager: fm)
        var skipNames = skipContainers
        skipNames.insert(stagingDirURL.lastPathComponent)

        var result = clearDirectoryChildrenSafely(at: fm.temporaryDirectory, skipNames: skipNames)

        // Clean only stale staging sessions while preserving active LCPackageStagingManager sessions.
        let beforeStagingCount = ((try? fm.contentsOfDirectory(atPath: stagingDirURL.path)) ?? []).count
        let beforeStagingBytes = (try? lcCalculateItemSize(at: stagingDirURL)) ?? 0
        LCPackageStagingManager.cleanupStaleStagingDirectories(fileManager: fm)
        let afterStagingCount = ((try? fm.contentsOfDirectory(atPath: stagingDirURL.path)) ?? []).count
        let afterStagingBytes = (try? lcCalculateItemSize(at: stagingDirURL)) ?? 0
        let removedStagingItems = max(0, beforeStagingCount - afterStagingCount)
        let removedStagingBytes = max(0, beforeStagingBytes - afterStagingBytes)
        result = result + LCCacheCleanupResult(removedItemCount: removedStagingItems, removedBytes: removedStagingBytes)
        return result
    }

    private static func clearHostCachesDirectorySafely(skipDownloads: Bool) -> (result: LCCacheCleanupResult, skippedDownloads: Bool) {
        let fm = FileManager.default
        guard let cachesDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return (.empty, false)
        }
        var skipCaches: Set<String> = ["StudioModuleCache"]
        let downloadsExists = fm.fileExists(atPath: cachesDir.appendingPathComponent("LCDownloads").path)
        if skipDownloads {
            skipCaches.insert("LCDownloads")
        }
        let cleaned = clearDirectoryChildrenSafely(at: cachesDir, skipNames: skipCaches)
        return (cleaned, skipDownloads && downloadsExists)
    }

    @MainActor
    private static func findNativeWindowScene(forDataUUID dataUUID: String) -> (scene: UIWindowScene, viewController: AppSceneViewController?)? {
        for rawScene in UIApplication.shared.connectedScenes {
            guard let scene = rawScene as? UIWindowScene else { continue }
            if let statusBar = scene.statusBarManager as? LCStatusBarManager,
               let vc = statusBar.nativeWindowViewController,
               vc.dataUUID?.caseInsensitiveCompare(dataUUID) == .orderedSame {
                return (scene, vc)
            }
            for window in scene.windows {
                var visited = Set<ObjectIdentifier>()
                if let vc = findAppSceneViewController(in: window.rootViewController, dataUUID: dataUUID, visited: &visited) {
                    return (scene, vc)
                }
            }
        }
        return nil
    }

    @MainActor
    private static func findAppSceneViewController(
        in root: UIViewController?,
        dataUUID: String,
        visited: inout Set<ObjectIdentifier>
    ) -> AppSceneViewController? {
        guard let root, visited.insert(ObjectIdentifier(root)).inserted else { return nil }
        if let appVC = root as? AppSceneViewController,
           appVC.dataUUID?.caseInsensitiveCompare(dataUUID) == .orderedSame {
            return appVC
        }
        for child in root.children {
            if let found = findAppSceneViewController(in: child, dataUUID: dataUUID, visited: &visited) {
                return found
            }
        }
        if let presented = root.presentedViewController,
           let found = findAppSceneViewController(in: presented, dataUUID: dataUUID, visited: &visited) {
            return found
        }
        return nil
    }

    private static func appendTweakDirectoryListing(
        at baseURL: URL,
        assignedAppsByFolder: [String: [String]],
        to lines: inout [String]
    ) {
        let fm = FileManager.default
        let rawEntries = (try? fm.contentsOfDirectory(atPath: baseURL.path))?.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        } ?? []

        var folders: [String] = []
        var items: [String] = []

        for rawName in rawEntries {
            if rawName.lowercased() == "tweakinfo.plist" || rawName == ".DS_Store" {
                continue
            }
            let itemURL = baseURL.appendingPathComponent(rawName)
            var childIsDir: ObjCBool = false
            guard fm.fileExists(atPath: itemURL.path, isDirectory: &childIsDir) else { continue }

            let isEnabled = !rawName.hasSuffix(disabledSuffix)
            let displayName = isEnabled ? rawName : String(rawName.dropLast(disabledSuffix.count))
            let isFramework = childIsDir.boolValue && displayName.lowercased().hasSuffix(".framework")
            let isDylib = !childIsDir.boolValue && displayName.lowercased().hasSuffix(".dylib")
            let size = (try? lcCalculateItemSize(at: itemURL)) ?? 0

            if childIsDir.boolValue && !isFramework {
                let subCount = ((try? fm.contentsOfDirectory(atPath: itemURL.path)) ?? [])
                    .filter { $0.lowercased() != "tweakinfo.plist" && $0 != ".DS_Store" }.count
                let assigned = assignedAppsByFolder[displayName] ?? []
                let assignedText = assigned.isEmpty ? "none" : assigned.joined(separator: ", ")
                folders.append("- [FOLDER] \(displayName) | enabled=\(isEnabled) | items=\(subCount) | size=\(formatBytes(size)) | assigned_apps=[\(assignedText)]")
            } else if isDylib || isFramework {
                let kindTag = isFramework ? "FRAMEWORK" : "DYLIB"
                let sigStatus = signatureSummary(for: itemURL, isFramework: isFramework)
                let protectedTag = displayName.lowercased() == "tweakloader.dylib" ? " [SYSTEM_LOADER]" : ""
                items.append("- [\(kindTag)] \(displayName) | enabled=\(isEnabled) | size=\(formatBytes(size)) | signed=\(sigStatus)\(protectedTag)")
            } else {
                items.append("- [FILE] \(displayName) | enabled=\(isEnabled) | size=\(formatBytes(size))")
            }
        }

        if !folders.isEmpty {
            lines.append("Folders (\(folders.count)):")
            lines.append(contentsOf: folders)
        }
        if !items.isEmpty {
            lines.append("Tweaks & Files (\(items.count)):")
            lines.append(contentsOf: items)
        }
        if folders.isEmpty && items.isEmpty {
            lines.append("  (empty)")
        }
    }

    private static func isTopLevelTweakDirectory(_ target: ResolvedTweakTarget, fileManager fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: target.actualURL.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return !target.displayName.lowercased().hasSuffix(".framework")
            && target.parentURL.standardizedFileURL.path == LCPath.tweakPath.standardizedFileURL.path
    }

    private static func nextAvailableCopyURL(for proposedURL: URL, isDirectory: Bool) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: proposedURL.path) else {
            return proposedURL
        }
        let rawName = proposedURL.lastPathComponent
        let isDisabled = rawName.hasSuffix(disabledSuffix)
        let activeName = isDisabled ? String(rawName.dropLast(disabledSuffix.count)) : rawName
        let activeURL = URL(fileURLWithPath: activeName)
        let ext = activeURL.pathExtension
        let base = activeURL.deletingPathExtension().lastPathComponent
        let parent = proposedURL.deletingLastPathComponent()
        let suffix = isDisabled ? disabledSuffix : ""
        var index = 2
        while true {
            let candidateName = ext.isEmpty ? "\(base)-\(index)\(suffix)" : "\(base)-\(index).\(ext)\(suffix)"
            let candidate = parent.appendingPathComponent(candidateName, isDirectory: isDirectory)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            index += 1
        }
    }

    private final class OnceContinuationBox<Result: Sendable>: @unchecked Sendable {
        private struct State: Sendable {
            var finished = false
            var continuation: CheckedContinuation<Result, Never>?
            var timeoutTask: Task<Void, Never>?
            var pendingResult: Result?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func attach(_ continuation: CheckedContinuation<Result, Never>) -> Bool {
            let immediate: Result? = state.withLock { s in
                if s.finished {
                    let pending = s.pendingResult
                    s.pendingResult = nil
                    return pending
                }
                s.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return false
            }
            return true
        }

        func setTimeoutTask(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { s -> Bool in
                if s.finished {
                    return true
                }
                s.timeoutTask = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        func finish(_ value: Result) {
            let (cont, timer): (CheckedContinuation<Result, Never>?, Task<Void, Never>?) = state.withLock { s in
                if s.finished {
                    return (nil, nil)
                }
                s.finished = true
                let t = s.timeoutTask
                s.timeoutTask = nil
                if let c = s.continuation {
                    s.continuation = nil
                    return (c, t)
                }
                s.pendingResult = value
                return (nil, t)
            }
            timer?.cancel()
            cont?.resume(returning: value)
        }
    }

    @MainActor
    private static func runCallbackWithTimeout<Result: Sendable>(
        seconds: Int,
        fallback: @escaping @Sendable (String) -> Result,
        start: @escaping @MainActor (@escaping @Sendable (Result) -> Void) -> Void
    ) async -> Result {
        let box = OnceContinuationBox<Result>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard box.attach(continuation) else { return }
                let timer = Task.detached {
                    try? await Task.sleep(for: .seconds(seconds))
                    box.finish(fallback("Timed out after \(seconds)s."))
                }
                box.setTimeoutTask(timer)
                start { value in
                    box.finish(value)
                }
            }
        } onCancel: {
            box.finish(fallback("Cancelled."))
        }
    }

    private static func resolveSafeContainerRelativePath(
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

    /// Resolves a local file or `.app` bundle strictly inside Documents/, StudioProjects/, AppGroup/, or tmp/.
    private static func resolveAllowedLocalArtifactPath(_ rawPath: String) -> ToolResolution<URL> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"), !trimmed.contains("\0") else {
            return .failure(errorOutcome("Invalid path '\(rawPath)'."))
        }

        let allowedRoots: [(prefix: String, url: URL)] = [
            ("documents/", LCPath.docPath),
            ("studioprojects/", LCPath.studioProjectsPath),
            ("appgroup/", LCPath.lcGroupDocPath),
            ("tmp/", FileManager.default.temporaryDirectory)
        ]

        let fm = FileManager.default

        if trimmed.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL
            for (_, root) in allowedRoots {
                let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
                if candidate.path.hasPrefix(rootPrefix) {
                    return .success(candidate)
                }
            }
            return .failure(errorOutcome("Blocked out-of-sandbox path '\(rawPath)'. Allowed roots: Documents/, StudioProjects/, AppGroup/, and tmp/."))
        }

        // Reject traversal components in relative paths.
        let lowered = trimmed.lowercased()
        for (prefix, root) in allowedRoots {
            if lowered.hasPrefix(prefix) {
                let remainder = String(trimmed.dropFirst(prefix.count))
                do {
                    let resolved = try resolveSafeContainerRelativePath(rootURL: root, relativePath: remainder, allowEmpty: false)
                    return .success(resolved)
                } catch {
                    return .failure(errorOutcome(error.localizedDescription))
                }
            }
        }

        // Try each allowed root in order for a bare relative path.
        for (_, root) in allowedRoots {
            if let resolved = try? resolveSafeContainerRelativePath(rootURL: root, relativePath: trimmed, allowEmpty: false),
               fm.fileExists(atPath: resolved.path) {
                return .success(resolved)
            }
        }

        return .failure(errorOutcome("Could not find '\(rawPath)' inside Documents/, StudioProjects/, AppGroup/, or tmp/."))
    }

    private struct ResolvedTweakTarget {
        let actualURL: URL
        let parentURL: URL
        let displayName: String
        let isEnabled: Bool
    }

    private static func resolveTweakTargetURL(folder: String, name: String) -> ResolvedTweakTarget? {
        let fm = FileManager.default

        if !name.isEmpty {
            guard isSafeSingleComponent(name) else { return nil }
            let parentURL: URL
            if folder.isEmpty {
                parentURL = LCPath.tweakPath
            } else {
                guard isSafeSingleComponent(folder) else { return nil }
                let enabledDir = LCPath.tweakPath.appendingPathComponent(folder, isDirectory: true)
                let disabledDir = LCPath.tweakPath.appendingPathComponent(folder + disabledSuffix, isDirectory: true)
                if fm.fileExists(atPath: enabledDir.path) {
                    parentURL = enabledDir
                } else if fm.fileExists(atPath: disabledDir.path) {
                    parentURL = disabledDir
                } else {
                    return nil
                }
            }

            let baseName = name.hasSuffix(disabledSuffix) ? String(name.dropLast(disabledSuffix.count)) : name
            let enabledURL = parentURL.appendingPathComponent(baseName)
            let disabledURL = parentURL.appendingPathComponent(baseName + disabledSuffix)
            if fm.fileExists(atPath: enabledURL.path) {
                return ResolvedTweakTarget(actualURL: enabledURL, parentURL: parentURL, displayName: baseName, isEnabled: true)
            }
            if fm.fileExists(atPath: disabledURL.path) {
                return ResolvedTweakTarget(actualURL: disabledURL, parentURL: parentURL, displayName: baseName, isEnabled: false)
            }
            return nil
        }

        guard !folder.isEmpty, isSafeSingleComponent(folder) else { return nil }
        let baseName = folder.hasSuffix(disabledSuffix) ? String(folder.dropLast(disabledSuffix.count)) : folder
        let enabledURL = LCPath.tweakPath.appendingPathComponent(baseName, isDirectory: true)
        let disabledURL = LCPath.tweakPath.appendingPathComponent(baseName + disabledSuffix, isDirectory: true)
        if fm.fileExists(atPath: enabledURL.path) {
            return ResolvedTweakTarget(actualURL: enabledURL, parentURL: LCPath.tweakPath, displayName: baseName, isEnabled: true)
        }
        if fm.fileExists(atPath: disabledURL.path) {
            return ResolvedTweakTarget(actualURL: disabledURL, parentURL: LCPath.tweakPath, displayName: baseName, isEnabled: false)
        }
        return nil
    }

    @MainActor
    private static func syncTweakFoldersAndNotify() {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: LCPath.tweakPath.path)) ?? []
        var folders: [String] = []
        for rawName in names {
            guard rawName.lowercased() != "tweakinfo.plist", rawName != ".DS_Store" else { continue }
            let url = LCPath.tweakPath.appendingPathComponent(rawName)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let displayName = rawName.hasSuffix(disabledSuffix)
                ? String(rawName.dropLast(disabledSuffix.count))
                : rawName
            guard !displayName.lowercased().hasSuffix(".framework"),
                  displayName.lowercased() != "tweakloader.dylib" else {
                continue
            }
            folders.append(displayName)
        }
        folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let model = DataManager.shared.model
        if model.tweakFolderNames != folders {
            model.tweakFolderNames = folders
        }
        NotificationCenter.default.post(name: LCTweakInstallService.tweaksNotificationName, object: nil)
    }

    private static func signatureSummary(for itemURL: URL, isFramework: Bool) -> String {
        let execURL: URL?
        if isFramework {
            execURL = Bundle(url: itemURL)?.executableURL
                ?? LCBoundedFileReader.resolveMachOExecutableURL(for: itemURL)
        } else {
            execURL = itemURL
        }
        guard let execURL else { return "no_executable" }
        let valid = execURL.path.withCString { checkCodeSignature($0) }
        return valid ? "valid" : "unsigned_or_invalid"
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

    @MainActor
    private static func matchContainer(in containers: [LCContainer], query: String) -> LCContainer? {
        if let exactFolder = containers.first(where: { $0.folderName.caseInsensitiveCompare(query) == .orderedSame }) {
            return exactFolder
        }
        if let exactName = containers.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame }) {
            return exactName
        }
        return containers.first {
            $0.folderName.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query)
        }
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

    @MainActor
    private static func appNotFoundOutcome(model: SharedModel, bundleId: String, name: String) -> LCAgentToolExecutionOutcome {
        let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
        return errorOutcome(
            "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample.isEmpty ? "(none)" : sample)"
        )
    }

    @MainActor
    private static func containerNotFoundOutcome(app: LCAppModel, query: String) -> LCAgentToolExecutionOutcome {
        let list = app.uiContainers.map { "\($0.name) [\($0.folderName)]" }.joined(separator: ", ")
        return errorOutcome(
            "Container '\(query)' was not found on '\(app.displayName)'. Available containers: \(list.isEmpty ? "(none)" : list)"
        )
    }

    private static func applyBoolSetting(
        key: String,
        value: LCJSONValue,
        current: Bool,
        set: (Bool) -> Void,
        changes: inout [String],
        unchanged: inout [String],
        errors: inout [String]
    ) {
        guard let next = value.boolValue else {
            errors.append("\(key): expected boolean.")
            return
        }
        if current != next {
            set(next)
            changes.append("\(key): \(current) -> \(next)")
        } else {
            unchanged.append("\(key): \(next)")
        }
    }

    private static func normalizeSettingKey(_ raw: String) -> String {
        var working = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if working.hasPrefix("ui") && working.count > 2 {
            let third = working[working.index(working.startIndex, offsetBy: 2)]
            if third.isUppercase {
                working = String(working.dropFirst(2))
            }
        }
        let chars = Array(working)
        var snake = ""
        for idx in chars.indices {
            let ch = chars[idx]
            if ch.isUppercase {
                if idx > 0 && !snake.hasSuffix("_") {
                    let prevIsLowerOrDigit = chars[idx - 1].isLowercase || chars[idx - 1].isNumber
                    let nextIsLower = (idx + 1 < chars.count) && chars[idx + 1].isLowercase
                    if prevIsLowerOrDigit || nextIsLower {
                        snake.append("_")
                    }
                }
                snake.append(ch.lowercased())
            } else {
                snake.append(ch)
            }
        }
        return snake.lowercased()
    }

    private static func orientationLockName(_ value: LCOrientationLock) -> String {
        switch value {
        case .Disabled: return "disabled"
        case .Landscape: return "landscape"
        case .Portrait: return "portrait"
        @unknown default: return "unknown(\(value.rawValue))"
        }
    }

    private static func multitaskSpecifiedName(_ value: MultitaskSpecified) -> String {
        switch value {
        case .default: return "default"
        case .no: return "no"
        case .yes: return "yes"
        @unknown default: return "unknown(\(value.rawValue))"
        }
    }

    private static func downloadStateName(_ state: LCDownloadTaskItem.State) -> String {
        switch state {
        case .queued: return "queued"
        case .downloading: return "downloading"
        case .paused: return "paused"
        case .installing(let phase): return "installing(\(phase))"
        case .completed: return "completed"
        case .failed(let message): return "failed(\(message))"
        }
    }

    private static func validateHTTPURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            return nil
        }
        return url
    }

    private static func isSafeSingleComponent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed == value
            && trimmed != "."
            && trimmed != ".."
            && !trimmed.contains("/")
            && !trimmed.contains("\\")
            && !trimmed.contains("\0")
    }

    private static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private static func formatMB(_ bytes: Int64) -> String {
        String(format: "%.2f MB", Double(max(0, bytes)) / 1_048_576.0)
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

    private static func arrayProp(_ itemType: String, _ description: String) -> LCJSONValue {
        .object([
            "type": .string("array"),
            "items": .object(["type": .string(itemType)]),
            "description": .string(description)
        ])
    }
}
