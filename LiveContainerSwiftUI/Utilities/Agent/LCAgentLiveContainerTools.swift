//
//  LCAgentLiveContainerTools.swift
//  LiveContainerSwiftUI
//
//  Full LiveContainer expert toolset for the on-device AI Agent:
//  installed app inspection & settings, multitask execution & window control,
//  IPA/.app installation, safe uninstallation, re-signing, data container
//  lifecycle, cache/temp cleanup, sandboxed container file write/delete,
//  modules management, AltStore/SideStore sources, download queue control,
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
    private static let protectedModuleNames: Set<String> = [
        "moduleloader.dylib",
        "tweakloader.dylib",
        "moduleinfo.plist",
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
                description: "Safely update one or more per-app settings on an installed LiveContainer app (persisted to LCAppInfo.plist), reset auto-clean stats, load/encode a JIT launch JS script, or read/update guest app Settings.bundle preferences, returning a before/after diff.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or relative .app folder name of the installed app."),
                        "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                        "container_folder_name": prop("string", "Optional container folderName or display name for Settings.bundle app_preferences (defaults to active selected container)."),
                        "settings": .object([
                            "type": .string("object"),
                            "description": .string("Map of per-app settings to update."),
                            "properties": .object([
                                "module_folder": prop("string", "Subfolder under Modules/, or 'none'/'' to clear."),
                                "dont_inject_module_loader": prop("boolean", "Skip injecting ModuleLoader."),
                                "dont_load_module_loader": prop("boolean", "Skip loading ModuleLoader at launch."),
                                "export_module_symbols_globally": prop("boolean", "Export module symbols globally."),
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
                                "jit_launch_script_js": prop("string", "Base64-encoded JIT launch JS script (legacy/direct), or '' to clear."),
                                "jit_launch_script_path": prop("string", "Sandbox path (Documents/, StudioProjects/, AppGroup/, tmp/) to a local .js file to read and Base64-encode as the JIT launch script, or '' to clear."),
                                "jit_launch_script_raw_js": prop("string", "Raw UTF-8 JavaScript source to Base64-encode and store as the JIT launch script, or '' to clear."),
                                "helper_processes_support": prop("boolean", "Enable helper processes (64-bit apps)."),
                                "classic_mode": prop("boolean", "Enable classic launch mode."),
                                "selected_32bit_emulator": prop("string", "32-bit emulator selection, or '' to clear."),
                                "debug_mode_enabled": prop("boolean", "Enable debug mode."),
                                "auto_clean_cache_on_launch": prop("boolean", "Auto-clean cache on launch."),
                                "reset_autoclean_stats": prop("boolean", "When true, resets recorded auto-clean cache savings statistics for this app."),
                                "remark": prop("string", "User note, or '' to clear."),
                                "read_app_preferences": prop("boolean", "When true, reads and returns the guest app's Settings.bundle preferences for the target container."),
                                "app_preferences": .object([
                                    "type": .string("object"),
                                    "description": .string("Map of guest app Settings.bundle preference keys to new values (use null to reset a key to its default).")
                                ])
                            ])
                        ])
                    ],
                    required: ["settings"]
                )
            ),

            // 2. App execution & multitask window control
            LCAgentToolDefinition(
                name: "run_app",
                description: "Smart-launch an installed LiveContainer app without unnecessarily restarting LiveContainer. Supports 'auto' (recommended), 'stage' (100% full-screen with Floating Agent Overlay & zero restart), 'multitask', 'debug_studio', 'standalone' (requires allow_standalone_restart=true), plus legacy 'fullscreen'/'default'. Optional attach_debug enables live LCDebugAgent inspection/scripting.",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or relative .app folder name of the installed app."),
                        "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                        "mode": enumProp(["auto", "stage", "multitask", "debug_studio", "standalone", "fullscreen", "default"], "Launch mode: 'auto' (default), 'stage' (full-screen without restart), 'multitask', 'debug_studio', 'standalone' (restarts host; guarded by allow_standalone_restart), or legacy 'fullscreen'/'default'."),
                        "attach_debug": prop("boolean", "Attach LCDebugAgent for live telemetry, logs, network, UI inspection, and JIT-less JS scripting (default false)."),
                        "allow_standalone_restart": prop("boolean", "Explicitly allow a standalone launch that restarts LiveContainer and interrupts the active Agent session (default false)."),
                        "show_floating_overlay": prop("boolean", "Show the Floating Agent Overlay so the user can watch and steer live (default true)."),
                        "container_folder_name": prop("string", "Optional container folderName or display name to select before launch."),
                        "url": prop("string", "Optional URL scheme string to hand off on launch (legacy compatibility)."),
                        "force_jit": prop("boolean", "Optional override forcing JIT on or off for this launch (legacy compatibility).")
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
                description: "Re-patch and code-sign an installed LiveContainer app (and its assigned/global modules) with realtime signing progress.",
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
                description: "Estimate reclaimable cache/deep-clean bytes ('estimate') or clear caches, temp files, host caches, icon caches, or opt-in deep-clean targets ('deep_clean'), reporting items/bytes freed. Safe tiers preserve WebKit stores, active guest host-tmp folders, active LCStaging sessions, StudioModuleCache, and LCDownloads while any download is incomplete.",
                inputSchema: schema(
                    properties: [
                        "scope": enumProp(["app", "all_apps", "temp", "host_caches", "icons", "all", "estimate", "deep_clean"], "Cleanup or read-only estimate scope."),
                        "bundle_id": prop("string", "Target app bundle ID (required for scope='app'; optional for scope='estimate')."),
                        "name": prop("string", "Target app display name (if bundle_id omitted for scope='app' or 'estimate')."),
                        "reset_autoclean_stats": prop("boolean", "Reset recorded auto-clean savings stats for cleared app(s) (default false)."),
                        "include_user_managed_assets": prop("boolean", "For scope='deep_clean': remove com.apple.UserManagedAssets caches (default false)."),
                        "include_webkit_site_data": prop("boolean", "For scope='deep_clean': wipe all WebKit cookies/site data across containers (requires confirm=true; default false)."),
                        "include_studio_module_cache": prop("boolean", "For scope='deep_clean': clear StudioModuleCache PCM cache (default false)."),
                        "include_app_icon_caches": prop("boolean", "For scope='deep_clean': clear generated app icon caches (default false)."),
                        "include_unused_containers_and_orphan_temp": prop("boolean", "For scope='deep_clean': permanently remove unbound/unused data containers, their Keychain/WebKit data, and orphan temp folders (requires confirm=true; default false)."),
                        "confirm": prop("boolean", "Must be explicitly true for scope='deep_clean' when include_webkit_site_data or include_unused_containers_and_orphan_temp is true.")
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

            // 5. Modules management
            LCAgentToolDefinition(
                name: "modules_list",
                description: "List module folders, .dylib modules, and .framework bundles in Modules/ (and optionally shared App Group modules) with enabled state, size, signature status, and assigned apps.",
                inputSchema: schema(
                    properties: [
                        "folder": prop("string", "Optional module subfolder name inside Modules/ to inspect."),
                        "include_shared": prop("boolean", "Also include shared App Group modules discovered by LCModuleDependencyResolver (default false).")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "module_manage",
                description: "Manage modules: create_folder, assign_to_app, enable, disable, sign_folder, install_local, delete (confirm=true), inspect, rename, move, copy, or extract_from_app. Protects ModuleLoader.dylib & ModuleInfo.plist.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["create_folder", "assign_to_app", "enable", "disable", "sign_folder", "install_local", "delete", "inspect", "rename", "move", "copy", "extract_from_app"], "Module management action."),
                        "folder": prop("string", "Module subfolder name (omit for global root; '' or 'none' with assign_to_app to unassign)."),
                        "name": prop("string", "Module file/framework/folder name (or folder name for create_folder)."),
                        "new_name": prop("string", "New single-component name for 'rename'."),
                        "destination_folder": prop("string", "Destination module subfolder for 'move'/'copy'/'extract_from_app' ('' for global root)."),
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
                description: "Inspect and control the background download/install queue: list, download_ipa (http/https), download_module, update_app, update_all, pause, resume, cancel, retry, or clear_completed.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["list", "download_ipa", "download_module", "update_app", "update_all", "pause", "resume", "cancel", "retry", "clear_completed"], "Download queue action."),
                        "url": prop("string", "HTTP/HTTPS download URL (for 'download_ipa' or 'download_module')."),
                        "display_name": prop("string", "Optional display label for the download task."),
                        "bundle_id": prop("string", "Target app bundle ID (for 'update_app' or in-place 'download_ipa')."),
                        "source_url": prop("string", "Optional HTTP/HTTPS AltStore source URL metadata for 'download_ipa'."),
                        "version": prop("string", "Optional marketing version metadata for 'download_ipa'."),
                        "build_version": prop("string", "Optional build version metadata for 'download_ipa'."),
                        "module_folder": prop("string", "Optional destination subfolder inside Modules/ for 'download_module'."),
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

    /// Upgraded Smart Launch definition for `open_app_debug_studio` (exposed for tool registry wiring).
    static var openAppDebugStudioDefinition: LCAgentToolDefinition {
        LCAgentToolDefinition(
            name: "open_app_debug_studio",
            description: "Launch an installed LiveContainer app with LCDebugAgent attached for live runtime inspection, logs, network capture, screenshots, UI driving, and JIT-less JS scripting. Defaults to Smart Launch ('auto'/'stage') with the Floating Agent Overlay so the user can watch and steer live without a process restart.",
            inputSchema: schema(
                properties: [
                    "bundle_id": prop("string", "Installed app bundle identifier or relative .app folder name."),
                    "name": prop("string", "Installed app display name (used if bundle_id is omitted)."),
                    "mode": enumProp(["auto", "stage", "multitask", "debug_studio", "standalone", "fullscreen", "default"], "Launch mode: 'auto' (default), 'stage' (full-screen with Floating Agent Overlay), 'multitask', 'debug_studio', 'standalone', or legacy 'fullscreen'/'default'."),
                    "attach_debug": prop("boolean", "Attach LCDebugAgent for live runtime tools (default true)."),
                    "allow_standalone_restart": prop("boolean", "Explicitly allow standalone restart (default false)."),
                    "show_floating_overlay": prop("boolean", "Show the Floating Agent Overlay while running (default true)."),
                    "container_folder_name": prop("string", "Optional container folderName or display name to select before launch.")
                ],
                required: []
            )
        )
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
        case "open_app_debug_studio":
            return await executeOpenAppDebugStudio(args: args, progressHandler: progressHandler)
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
        case "modules_list":
            return await executeModulesList(args: args)
        case "module_manage":
            return await executeModuleManage(args: args, progressHandler: progressHandler)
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
                "  - module_folder: \(app.uiModuleFolder ?? "(none)")",
                "  - dont_inject_module_loader: \(app.uiDontInjectModuleLoader)",
                "  - dont_load_module_loader: \(app.uiDontLoadModuleLoader)",
                "  - export_module_symbols_globally: \(app.uiExportModuleSymbolsGlobally)",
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

        if let bundlePath = snap.bundlePath, !bundlePath.isEmpty,
           let selectedContainer = snap.containers.first(where: { $0.isSelected }) ?? snap.containers.first,
           let containerURL = selectedContainer.url {
            let prefLines = await MainActor.run {
                readGuestSettingsBundleLines(
                    bundlePath: bundlePath,
                    bundleId: snap.bundleId,
                    containerURL: containerURL
                )
            }
            if !prefLines.isEmpty {
                lines.append("- settings_bundle_preferences (container=\(selectedContainer.name) [\(selectedContainer.folderName)]):")
                lines.append(contentsOf: prefLines)
            }
        }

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
        var readAppPrefsOutput: [String] = []
        var shouldSaveAppInfo = false

        for key in settingsDict.keys.sorted() {
            let value = settingsDict[key]!
            let normalizedKey = normalizeSettingKey(key)

            switch normalizedKey {
            case "module_folder":
                if app.uiIsShared {
                    errors.append("module_folder: cannot change module folder on shared apps via settings tool; convert to private or manage in App Settings.")
                    continue
                }
                let before = app.uiModuleFolder ?? "(none)"
                if case .null = value {
                    if app.uiModuleFolder == nil {
                        unchanged.append("module_folder: (none)")
                    } else {
                        app.uiModuleFolder = nil
                        changes.append("module_folder: \(before) -> (none)")
                    }
                } else if let str = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    if str.isEmpty || str.lowercased() == "none" {
                        if app.uiModuleFolder == nil {
                            unchanged.append("module_folder: (none)")
                        } else {
                            app.uiModuleFolder = nil
                            changes.append("module_folder: \(before) -> (none)")
                        }
                    } else if !isSafeSingleComponent(str) {
                        errors.append("module_folder: invalid folder name '\(str)'.")
                    } else {
                        let folderURL = LCPath.modulePath.appendingPathComponent(str, isDirectory: true)
                        var isDir: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                            errors.append("module_folder: folder '\(str)' does not exist under Modules/. Create it first with module_manage(action: 'create_folder').")
                            continue
                        }
                        if app.uiModuleFolder == str {
                            unchanged.append("module_folder: \(str)")
                        } else {
                            app.uiModuleFolder = str
                            changes.append("module_folder: \(before) -> \(str)")
                        }
                    }
                } else {
                    errors.append("module_folder: expected string or null.")
                }

            case "dont_inject_module_loader":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDontInjectModuleLoader, set: { app.uiDontInjectModuleLoader = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "dont_load_module_loader":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDontLoadModuleLoader, set: { app.uiDontLoadModuleLoader = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
            case "export_module_symbols_globally":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiExportModuleSymbolsGlobally, set: { app.uiExportModuleSymbolsGlobally = $0 }, changes: &changes, unchanged: &unchanged, errors: &errors)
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
                    shouldSaveAppInfo = true
                    changes.append("jit_launch_script_js: \(beforeDesc) -> \(afterDesc)")
                }

            case "jit_launch_script_path":
                let current = (app.jitLaunchScriptJs?.isEmpty == false) ? app.jitLaunchScriptJs : nil
                let beforeDesc = current.map { "set (\($0.count) base64 chars)" } ?? "(none)"
                if case .null = value {
                    if current == nil {
                        unchanged.append("jit_launch_script_js: (none)")
                    } else {
                        app.jitLaunchScriptJs = nil
                        shouldSaveAppInfo = true
                        changes.append("jit_launch_script_js: \(beforeDesc) -> (none)")
                    }
                } else if let rawPath = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    if rawPath.isEmpty {
                        if current == nil {
                            unchanged.append("jit_launch_script_js: (none)")
                        } else {
                            app.jitLaunchScriptJs = nil
                            shouldSaveAppInfo = true
                            changes.append("jit_launch_script_js: \(beforeDesc) -> (none)")
                        }
                    } else {
                        switch resolveAllowedLocalArtifactPath(rawPath) {
                        case .failure(let err):
                            errors.append("jit_launch_script_path: \(err.content)")
                        case .success(let fileURL):
                            do {
                                let scriptData: Data = try await Task.detached(priority: .userInitiated) {
                                    var isDir: ObjCBool = false
                                    guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue else {
                                        throw "Script file not found at '\(rawPath)'."
                                    }
                                    let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
                                    if let size = (attrs[.size] as? NSNumber)?.uint64Value, size > 2 * 1024 * 1024 {
                                        throw "Script file exceeds 2 MB limit."
                                    }
                                    return try Data(contentsOf: fileURL)
                                }.value
                                let encoded = scriptData.base64EncodedString()
                                if current == encoded {
                                    unchanged.append("jit_launch_script_js: set (\(encoded.count) base64 chars from \(fileURL.lastPathComponent))")
                                } else {
                                    app.jitLaunchScriptJs = encoded
                                    shouldSaveAppInfo = true
                                    changes.append("jit_launch_script_js: \(beforeDesc) -> set (\(scriptData.count) raw bytes -> \(encoded.count) base64 chars from '\(fileURL.lastPathComponent)')")
                                }
                            } catch {
                                errors.append("jit_launch_script_path: \(error.localizedDescription)")
                            }
                        }
                    }
                } else {
                    errors.append("jit_launch_script_path: expected string or null.")
                }

            case "jit_launch_script_raw_js":
                let current = (app.jitLaunchScriptJs?.isEmpty == false) ? app.jitLaunchScriptJs : nil
                let beforeDesc = current.map { "set (\($0.count) base64 chars)" } ?? "(none)"
                if case .null = value {
                    if current == nil {
                        unchanged.append("jit_launch_script_js: (none)")
                    } else {
                        app.jitLaunchScriptJs = nil
                        shouldSaveAppInfo = true
                        changes.append("jit_launch_script_js: \(beforeDesc) -> (none)")
                    }
                } else if let rawJS = value.stringValue {
                    if rawJS.isEmpty {
                        if current == nil {
                            unchanged.append("jit_launch_script_js: (none)")
                        } else {
                            app.jitLaunchScriptJs = nil
                            shouldSaveAppInfo = true
                            changes.append("jit_launch_script_js: \(beforeDesc) -> (none)")
                        }
                    } else {
                        let rawData = Data(rawJS.utf8)
                        if rawData.count > 2 * 1024 * 1024 {
                            errors.append("jit_launch_script_raw_js: script exceeds 2 MB limit.")
                            continue
                        }
                        let encoded = rawData.base64EncodedString()
                        if current == encoded {
                            unchanged.append("jit_launch_script_js: set (\(encoded.count) base64 chars)")
                        } else {
                            app.jitLaunchScriptJs = encoded
                            shouldSaveAppInfo = true
                            changes.append("jit_launch_script_js: \(beforeDesc) -> set (\(rawData.count) UTF-8 bytes -> \(encoded.count) base64 chars)")
                        }
                    }
                } else {
                    errors.append("jit_launch_script_raw_js: expected string or null.")
                }

            case "reset_autoclean_stats", "reset_auto_clean_stats":
                guard let flag = value.boolValue else {
                    errors.append("reset_autoclean_stats: expected boolean.")
                    continue
                }
                if flag {
                    if app.appInfo is BuiltInSideStoreAppInfo {
                        warnings.append("reset_autoclean_stats: not applicable to built-in SideStore.")
                    } else {
                        let prevTotal = app.appInfo.autoCleanTotalBytesSaved
                        app.appInfo.resetAutoCleanStats()
                        shouldSaveAppInfo = true
                        changes.append("reset_autoclean_stats: cleared (was \(formatBytes(prevTotal)))")
                    }
                } else {
                    unchanged.append("reset_autoclean_stats: false")
                }

            case "read_app_preferences":
                guard let flag = value.boolValue else {
                    errors.append("read_app_preferences: expected boolean.")
                    continue
                }
                if flag {
                    guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                        errors.append("read_app_preferences: app bundle path unavailable.")
                        continue
                    }
                    let containerQuery = trimmedArg(args, "container_folder_name")
                    let targetContainer: LCContainer?
                    if containerQuery.isEmpty {
                        targetContainer = app.uiSelectedContainer ?? app.uiContainers.first
                    } else {
                        targetContainer = matchContainer(in: app.uiContainers, query: containerQuery)
                    }
                    guard let container = targetContainer else {
                        errors.append("read_app_preferences: target container not found (launch app or create a container first).")
                        continue
                    }
                    do {
                        let (containerURL, stopAccess) = try resolveAccessibleContainerURL(container)
                        defer { stopAccess() }
                        let prefLines = readGuestSettingsBundleLines(
                            bundlePath: bundlePath,
                            bundleId: app.bundleIdentifier,
                            containerURL: containerURL
                        )
                        if prefLines.isEmpty {
                            readAppPrefsOutput = ["  (app has no Settings.bundle preferences)"]
                        } else {
                            readAppPrefsOutput = prefLines
                        }
                    } catch {
                        errors.append("read_app_preferences: \(error.localizedDescription)")
                    }
                }

            case "app_preferences":
                guard let prefUpdates = value.objectValue else {
                    errors.append("app_preferences: expected JSON object of {key: value | null}.")
                    continue
                }
                if prefUpdates.isEmpty {
                    unchanged.append("app_preferences: (empty)")
                    continue
                }
                guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                    errors.append("app_preferences: app bundle path unavailable.")
                    continue
                }
                let containerQuery = trimmedArg(args, "container_folder_name")
                let targetContainer: LCContainer?
                if containerQuery.isEmpty {
                    targetContainer = app.uiSelectedContainer ?? app.uiContainers.first
                } else {
                    targetContainer = matchContainer(in: app.uiContainers, query: containerQuery)
                }
                guard let container = targetContainer else {
                    errors.append("app_preferences: target container not found (specify container_folder_name or create a container first).")
                    continue
                }
                do {
                    let (containerURL, stopAccess) = try resolveAccessibleContainerURL(container)
                    defer { stopAccess() }
                    applyGuestSettingsBundleUpdates(
                        updates: prefUpdates,
                        bundlePath: bundlePath,
                        bundleId: app.bundleIdentifier,
                        containerURL: containerURL,
                        changes: &changes,
                        unchanged: &unchanged,
                        errors: &errors
                    )
                } catch {
                    errors.append("app_preferences: \(error.localizedDescription)")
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

        if !changes.isEmpty || shouldSaveAppInfo {
            app.appInfo.save()
            LCLaunchCatalogSync.syncFromSharedModel()
        }

        var lines: [String] = []
        if changes.isEmpty {
            if readAppPrefsOutput.isEmpty {
                lines.append("No settings were changed for '\(app.displayName)' (\(app.bundleIdentifier)).")
            } else {
                lines.append("Guest app Settings.bundle preferences for '\(app.displayName)' (\(app.bundleIdentifier)):")
                lines.append(contentsOf: readAppPrefsOutput)
            }
        } else {
            lines.append("Updated \(changes.count) setting(s) for '\(app.displayName)' (\(app.bundleIdentifier)):")
            for c in changes {
                lines.append("  - \(c)")
            }
            if !readAppPrefsOutput.isEmpty {
                lines.append("Settings.bundle preferences:")
                lines.append(contentsOf: readAppPrefsOutput)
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

    // MARK: - 3. run_app & open_app_debug_studio (Smart Launch via LCLiveRuntimeLauncher)

    private static func positivePID(_ value: Int32?) -> Int? {
        guard let value, value > 0 else { return nil }
        return Int(value)
    }

    private static func positivePID(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    private static func nonEmptyLaunchMessage(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    @MainActor
    private static func executeRunApp(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        await executeSmartLaunch(
            args: args,
            defaultAttachDebug: false,
            defaultMode: .auto,
            toolLabel: "run_app",
            progressHandler: progressHandler
        )
    }

    @MainActor
    static func executeOpenAppDebugStudio(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome {
        await executeSmartLaunch(
            args: args,
            defaultAttachDebug: true,
            defaultMode: .auto,
            toolLabel: "open_app_debug_studio",
            progressHandler: progressHandler
        )
    }

    @MainActor
    private static func executeSmartLaunch(
        args: [String: LCJSONValue],
        defaultAttachDebug: Bool,
        defaultMode: LCLiveLaunchMode,
        toolLabel: String,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide either 'bundle_id' or 'name' to launch an installed app.")
        }

        let attachDebug = args["attach_debug"]?.boolValue ?? defaultAttachDebug
        let allowStandaloneRestart = args["allow_standalone_restart"]?.boolValue ?? false
        let showFloatingOverlay = args["show_floating_overlay"]?.boolValue ?? true
        let modeRaw = (args["mode"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let launchMode: LCLiveLaunchMode
        switch modeRaw {
        case "", "auto", "default":
            launchMode = defaultMode
        case "stage":
            launchMode = .stage
        case "multitask":
            launchMode = .multitask
        case "debug_studio", "debugstudio":
            launchMode = .debugStudio
        case "standalone":
            launchMode = .standalone
        case "fullscreen":
            if attachDebug && !allowStandaloneRestart {
                launchMode = .stage
            } else {
                launchMode = .standalone
            }
        default:
            return errorOutcome(
                "Invalid mode '\(modeRaw)'. Allowed values: 'auto', 'stage', 'multitask', 'debug_studio', 'standalone', 'fullscreen', or 'default'."
            )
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

        var resolvedContainerFolder: String? = nil
        if !containerArg.isEmpty {
            guard let matched = matchContainer(in: app.uiContainers, query: containerArg) else {
                let available = app.uiContainers.map { "\($0.name) [\($0.folderName)]" }.joined(separator: ", ")
                return errorOutcome("Container '\(containerArg)' not found on '\(app.displayName)'. Available: \(available.isEmpty ? "(none)" : available)")
            }
            app.uiSelectedContainer = matched
            resolvedContainerFolder = matched.folderName
        }

        let modeDesc = launchMode.rawValue
        progressHandler?("Launching \(app.displayName)…", "\(modeDesc)\(attachDebug ? " + debug" : "")")

        let result = await LCLiveRuntimeLauncher.launch(
            app: app,
            mode: launchMode,
            attachDebug: attachDebug,
            allowStandaloneRestart: allowStandaloneRestart,
            showFloatingAgentOverlay: showFloatingOverlay
        )

        let modeUsedLabel = result.modeUsed
        let messageText = nonEmptyLaunchMessage(result.message)

        if result.requiresStandaloneConfirmation && !result.ok {
            var lines: [String] = [
                "Standalone launch confirmation required for '\(app.displayName)' (\(app.bundleIdentifier)):"
            ]
            if !messageText.isEmpty {
                lines.append("- detail: \(messageText)")
            }
            lines.append("- mode_requested: \(modeDesc) | mode_used: \(modeUsedLabel)")
            lines.append("- recommendation: Use mode='stage' (with attach_debug=\(attachDebug)) for 100% full-screen live execution with the Floating Agent Overlay and zero process restart, OR ask the user for confirmation and re-run with allow_standalone_restart=true.")
            return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"), isError: true)
        }

        if !result.ok {
            let reason = messageText.isEmpty ? "Unknown launch failure (mode=\(modeUsedLabel))." : messageText
            return errorOutcome("Failed to launch '\(app.displayName)' via \(toolLabel): \(reason)")
        }

        let activeContainer = resolvedContainerFolder ?? app.uiSelectedContainer?.folderName ?? "(auto)"
        var lines: [String] = [
            "Launched '\(app.displayName)' (\(app.bundleIdentifier)) via Smart Launch:",
            "- mode_used: \(modeUsedLabel)",
            "- attach_debug: \(attachDebug)",
            "- floating_overlay: \(showFloatingOverlay)",
            "- container: \(activeContainer)"
        ]
        if let pid = positivePID(result.pid) {
            lines.append("- pid: \(pid)")
        }
        if !messageText.isEmpty {
            lines.append("- status: \(messageText)")
        }
        if modeRaw == "fullscreen" && launchMode == .stage {
            lines.append("- note: Mapped legacy mode='fullscreen' to 'stage' because attach_debug=true and allow_standalone_restart=false (full-screen without restarting LiveContainer).")
        }
        if !urlStr.isEmpty {
            lines.append("- note: Legacy handoff url='\(urlStr)' was supplied; Smart Launch manages the live runtime session directly.")
        }
        if let forceJIT {
            lines.append("- note: Legacy force_jit=\(forceJIT) was supplied; configure per-app JIT in app_update_settings or attach JIT live via debug_inspect(action: 'attach_jit').")
        }
        if attachDebug {
            lines.append("- next: Use debug_status, debug_inspect (ui_tree_rich, heap_choose, object_inspect, notifications_observers, db_list/db_query, fs_list/fs_read), debug_script (JIT-less JS), debug_capture_screenshot, or debug_drive_ui.")
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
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

    private static func executeAppClearCache(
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

    // MARK: - 14. modules_list

    private static func executeModulesList(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let folderArg = trimmedArg(args, "folder")
        let includeShared = args["include_shared"]?.boolValue ?? false
        if !folderArg.isEmpty && !isSafeSingleComponent(folderArg) {
            return errorOutcome("Invalid module folder name '\(folderArg)'.")
        }

        let assignedAppsByFolder: [String: [String]] = await MainActor.run {
            var map: [String: [String]] = [:]
            let model = DataManager.shared.model
            let apps = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
            for app in apps {
                if let folder = app.uiModuleFolder, !folder.isEmpty {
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
                let baseURL = LCPath.modulePath
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: baseURL.path, isDirectory: &isDir), isDir.boolValue {
                    lines.append("LiveContainer Modules (Global root: Modules/):")
                    Self.appendModuleDirectoryListing(at: baseURL, assignedAppsByFolder: assignedAppsByFolder, to: &lines)
                } else {
                    lines.append("Modules directory is currently empty (no private modules installed yet).")
                }
            } else {
                let enabledURL = LCPath.modulePath.appendingPathComponent(folderArg, isDirectory: true)
                let disabledURL = LCPath.modulePath.appendingPathComponent(folderArg + Self.disabledSuffix, isDirectory: true)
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
                    lines.append("Module Folder 'Modules/\(baseURL.lastPathComponent)/' (assigned apps: \(assignedText)):")
                    Self.appendModuleDirectoryListing(at: baseURL, assignedAppsByFolder: assignedAppsByFolder, to: &lines)
                } else {
                    privateFound = false
                }
            }

            if includeShared {
                let privRoot = LCPath.modulePath.standardizedFileURL.path
                let sharedRoot = LCPath.lcGroupModulePath.standardizedFileURL.path
                let sharedPrefix = sharedRoot.hasSuffix("/") ? sharedRoot : sharedRoot + "/"
                if privRoot == sharedRoot {
                    if !privateFound {
                        return .failure(Self.errorOutcome("Module folder '\(folderArg)' was not found in Modules/."))
                    }
                    lines.append("")
                    lines.append("Shared App Group Modules: (same path as private Modules/ — no separate App Group)")
                } else {
                    let discovered = LCModuleDependencyResolver.discoverLiveContainerModules(
                        appModuleFolder: folderArg.isEmpty ? nil : folderArg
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
                        return .failure(Self.errorOutcome("Module folder '\(folderArg)' was not found in private or shared Modules/."))
                    }
                    if !lines.isEmpty { lines.append("") }
                    lines.append("Shared App Group Modules (\(sharedSections.count) section(s)):")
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
                return .failure(Self.errorOutcome("Module folder '\(folderArg)' was not found in Modules/."))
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

    // MARK: - 15. module_manage

    @MainActor
    private static func executeModuleManage(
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
            "list", "download_ipa", "download_module", "update_app", "update_all",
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
                case .module(let destPath):
                    kindLabel = "Module -> \(URL(fileURLWithPath: destPath).lastPathComponent)"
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

        case "download_module":
            let rawURL = trimmedArg(args, "url")
            guard let url = validateHTTPURL(rawURL) else {
                return errorOutcome("Provide a valid http:// or https:// 'url' for download_module.")
            }
            let displayName = trimmedArg(args, "display_name")
            let moduleFolder = trimmedArg(args, "module_folder")
            let destFolder: URL
            if moduleFolder.isEmpty {
                destFolder = LCPath.modulePath
            } else {
                guard isSafeSingleComponent(moduleFolder) else {
                    return errorOutcome("Invalid module_folder '\(moduleFolder)'.")
                }
                destFolder = LCPath.modulePath.appendingPathComponent(moduleFolder, isDirectory: true)
                try? FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)
            }
            let item = dm.enqueueModuleDownload(
                url: url,
                displayName: displayName.isEmpty ? nil : displayName,
                destinationFolder: destFolder
            )
            return LCAgentToolExecutionOutcome(
                content: "Enqueued module download '\(item.displayName)' -> '\(destFolder.lastPathComponent)/' (task_id=\(item.id.uuidString))."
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
        let activeJITEnabler = JITEnablerType.resolved(from: LCUtils.appGroupUserDefault)
        let builtInJITState: String = {
            switch LCBuiltInJITService.shared.state {
            case .idle: return "idle"
            case .connecting(let msg): return "connecting(\(msg))"
            case .attaching(let msg): return "attaching(\(msg))"
            case .active(let pid, let bid, let name, let mode): return "active(\(name)/\(bid), pid=\(pid), mode=\(mode))"
            case .failed(let reason): return "failed(\(reason))"
            }
        }()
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
            "- jit: enabler=\(activeJITEnabler.displayName) (\(activeJITEnabler.rawValue)), builtin_state=\(builtInJITState)",
            multitaskLine,
            "- apps: visible=\(model.apps.count), hidden=\(model.hiddenApps.count) (unlocked=\(model.isHiddenAppUnlocked)), arm32_emulators=\(model.arm32EmuApps.count)",
            "- modules: folders=\(model.moduleFolderNames.count) | active_downloads=\(activeDownloads)",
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
                lines.append("- modules: \(formatBytes(breakdown.modulesSize))")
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

    private static func appendModuleDirectoryListing(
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
            let lowerRaw = rawName.lowercased()
            if lowerRaw == "moduleinfo.plist" || lowerRaw == "tweakinfo.plist" || rawName == ".DS_Store" {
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
                    .filter {
                        let lower = $0.lowercased()
                        return lower != "moduleinfo.plist" && lower != "tweakinfo.plist" && $0 != ".DS_Store"
                    }.count
                let assigned = assignedAppsByFolder[displayName] ?? []
                let assignedText = assigned.isEmpty ? "none" : assigned.joined(separator: ", ")
                folders.append("- [FOLDER] \(displayName) | enabled=\(isEnabled) | items=\(subCount) | size=\(formatBytes(size)) | assigned_apps=[\(assignedText)]")
            } else if isDylib || isFramework {
                let kindTag = isFramework ? "FRAMEWORK" : "DYLIB"
                let sigStatus = signatureSummary(for: itemURL, isFramework: isFramework)
                let lowerDisplay = displayName.lowercased()
                let protectedTag = (lowerDisplay == "moduleloader.dylib" || lowerDisplay == "tweakloader.dylib") ? " [SYSTEM_LOADER]" : ""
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
            lines.append("Modules & Files (\(items.count)):")
            lines.append(contentsOf: items)
        }
        if folders.isEmpty && items.isEmpty {
            lines.append("  (empty)")
        }
    }

    private static func isTopLevelModuleDirectory(_ target: ResolvedModuleTarget, fileManager fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: target.actualURL.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return !target.displayName.lowercased().hasSuffix(".framework")
            && target.parentURL.standardizedFileURL.path == LCPath.modulePath.standardizedFileURL.path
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

    private struct ResolvedModuleTarget {
        let actualURL: URL
        let parentURL: URL
        let displayName: String
        let isEnabled: Bool
    }

    private static func resolveModuleTargetURL(folder: String, name: String) -> ResolvedModuleTarget? {
        let fm = FileManager.default

        if !name.isEmpty {
            guard isSafeSingleComponent(name) else { return nil }
            let parentURL: URL
            if folder.isEmpty {
                parentURL = LCPath.modulePath
            } else {
                guard isSafeSingleComponent(folder) else { return nil }
                let enabledDir = LCPath.modulePath.appendingPathComponent(folder, isDirectory: true)
                let disabledDir = LCPath.modulePath.appendingPathComponent(folder + disabledSuffix, isDirectory: true)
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
                return ResolvedModuleTarget(actualURL: enabledURL, parentURL: parentURL, displayName: baseName, isEnabled: true)
            }
            if fm.fileExists(atPath: disabledURL.path) {
                return ResolvedModuleTarget(actualURL: disabledURL, parentURL: parentURL, displayName: baseName, isEnabled: false)
            }
            return nil
        }

        guard !folder.isEmpty, isSafeSingleComponent(folder) else { return nil }
        let baseName = folder.hasSuffix(disabledSuffix) ? String(folder.dropLast(disabledSuffix.count)) : folder
        let enabledURL = LCPath.modulePath.appendingPathComponent(baseName, isDirectory: true)
        let disabledURL = LCPath.modulePath.appendingPathComponent(baseName + disabledSuffix, isDirectory: true)
        if fm.fileExists(atPath: enabledURL.path) {
            return ResolvedModuleTarget(actualURL: enabledURL, parentURL: LCPath.modulePath, displayName: baseName, isEnabled: true)
        }
        if fm.fileExists(atPath: disabledURL.path) {
            return ResolvedModuleTarget(actualURL: disabledURL, parentURL: LCPath.modulePath, displayName: baseName, isEnabled: false)
        }
        return nil
    }

    @MainActor
    private static func syncModuleFoldersAndNotify() {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: LCPath.modulePath.path)) ?? []
        var folders: [String] = []
        for rawName in names {
            let lowerRaw = rawName.lowercased()
            guard lowerRaw != "moduleinfo.plist", lowerRaw != "tweakinfo.plist", rawName != ".DS_Store" else { continue }
            let url = LCPath.modulePath.appendingPathComponent(rawName)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let displayName = rawName.hasSuffix(disabledSuffix)
                ? String(rawName.dropLast(disabledSuffix.count))
                : rawName
            let lowerDisplay = displayName.lowercased()
            guard !lowerDisplay.hasSuffix(".framework"),
                  lowerDisplay != "moduleloader.dylib",
                  lowerDisplay != "tweakloader.dylib" else {
                continue
            }
            folders.append(displayName)
        }
        folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let model = DataManager.shared.model
        if model.moduleFolderNames != folders {
            model.moduleFolderNames = folders
        }
        NotificationCenter.default.post(name: LCModuleInstallService.modulesNotificationName, object: nil)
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

    // MARK: - Guest App Settings.bundle Preferences Bridge

    private struct GuestPreferenceSpecifier {
        let key: String
        let type: String
        let title: String
        let pane: String
        let suiteName: String
        let defaultValue: Any?
        let trueValue: Any?
        let falseValue: Any?
        let values: [Any]?
        let titles: [String]?
        let minimumValue: Float?
        let maximumValue: Float?
    }

    @MainActor
    private static func loadGuestSettingsBundleSpecifiers(
        bundlePath: String,
        bundleId: String
    ) -> [GuestPreferenceSpecifier] {
        let settingsBundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            .appendingPathComponent("Settings.bundle", isDirectory: true)
        guard let settingsBundle = Bundle(url: settingsBundleURL) else {
            return []
        }
        let enBundle = settingsBundle.path(forResource: "en", ofType: "lproj").flatMap(Bundle.init(path:))
        var result: [GuestPreferenceSpecifier] = []
        var visited = Set<String>()

        func localize(_ raw: String, table: String?) -> String {
            guard let table, !table.isEmpty else { return raw }
            let localized = NSLocalizedString(raw, tableName: table, bundle: settingsBundle, comment: "")
            if localized != raw { return localized }
            if let fallback = enBundle?.localizedString(forKey: raw, value: nil, table: table) {
                return fallback
            }
            return raw
        }

        func walk(plistName: String, depth: Int) {
            guard depth < 8 else { return }
            let normalizedName = plistName.hasSuffix(".plist") ? String(plistName.dropLast(6)) : plistName
            guard !normalizedName.isEmpty, visited.insert(normalizedName.lowercased()).inserted else { return }
            let plistURL = settingsBundleURL.appendingPathComponent(normalizedName).appendingPathExtension("plist")
            guard let dict = NSDictionary(contentsOf: plistURL) as? [String: Any],
                  let items = dict["PreferenceSpecifiers"] as? [[String: Any]] else {
                return
            }
            let suiteName = (dict["ApplicationGroupContainerIdentifier"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? bundleId
            let table = dict["StringsTable"] as? String

            for item in items {
                guard let type = item["Type"] as? String else { continue }
                if type == "PSChildPaneSpecifier" {
                    if let file = item["File"] as? String, !file.isEmpty {
                        walk(plistName: file, depth: depth + 1)
                    }
                    continue
                }
                guard type == "PSTitleValueSpecifier"
                    || type == "PSTextFieldSpecifier"
                    || type == "PSMultiValueSpecifier"
                    || type == "PSRadioGroupSpecifier"
                    || type == "PSToggleSwitchSpecifier"
                    || type == "PSSliderSpecifier",
                    let key = item["Key"] as? String, !key.isEmpty else {
                    continue
                }
                let rawTitle = (item["Title"] as? String) ?? key
                let rawTitles = item["Titles"] as? [String]
                let localizedTitles = rawTitles?.map { localize($0, table: table) }
                let minVal = (item["MinimumValue"] as? NSNumber)?.floatValue
                let maxVal = (item["MaximumValue"] as? NSNumber)?.floatValue

                result.append(GuestPreferenceSpecifier(
                    key: key,
                    type: type,
                    title: localize(rawTitle, table: table),
                    pane: normalizedName,
                    suiteName: suiteName,
                    defaultValue: item["DefaultValue"],
                    trueValue: item["TrueValue"],
                    falseValue: item["FalseValue"],
                    values: item["Values"] as? [Any],
                    titles: localizedTitles,
                    minimumValue: minVal,
                    maximumValue: maxVal
                ))
            }
        }

        walk(plistName: "Root", depth: 0)
        return result
    }

    @MainActor
    private static func readGuestSettingsBundleLines(
        bundlePath: String,
        bundleId: String,
        containerURL: URL
    ) -> [String] {
        let specs = loadGuestSettingsBundleSpecifiers(bundlePath: bundlePath, bundleId: bundleId)
        guard !specs.isEmpty else { return [] }

        var defaultsCache: [String: UserDefaults] = [:]
        var lines: [String] = []
        for spec in specs.prefix(80) {
            let defaults: UserDefaults?
            if let cached = defaultsCache[spec.suiteName] {
                defaults = cached
            } else if let created = UserDefaults()._init(withSuiteName: spec.suiteName, container: containerURL) {
                defaultsCache[spec.suiteName] = created
                defaults = created
            } else {
                defaults = nil
            }
            let stored = defaults?.object(forKey: spec.key)
            let currentDesc = stored.map(formatPreferenceValue) ?? "(default: \(spec.defaultValue.map(formatPreferenceValue) ?? "nil"))"
            var meta: [String] = [spec.type]
            if !spec.title.isEmpty && spec.title != spec.key {
                meta.append("title='\(spec.title)'")
            }
            if let vals = spec.values, !vals.isEmpty {
                let preview = vals.prefix(8).map(formatPreferenceValue).joined(separator: "|")
                meta.append("values=[\(preview)\(vals.count > 8 ? "|…" : "")]")
            }
            if let minV = spec.minimumValue, let maxV = spec.maximumValue {
                meta.append("range=\(minV)...\(maxV)")
            }
            lines.append("  - \(spec.key) = \(currentDesc) (\(meta.joined(separator: ", ")))")
        }
        if specs.count > 80 {
            lines.append("  … and \(specs.count - 80) more preference key(s).")
        }
        return lines
    }

    @MainActor
    private static func applyGuestSettingsBundleUpdates(
        updates: [String: LCJSONValue],
        bundlePath: String,
        bundleId: String,
        containerURL: URL,
        changes: inout [String],
        unchanged: inout [String],
        errors: inout [String]
    ) {
        let specs = loadGuestSettingsBundleSpecifiers(bundlePath: bundlePath, bundleId: bundleId)
        guard !specs.isEmpty else {
            errors.append("app_preferences: this app has no Settings.bundle preferences.")
            return
        }
        let specByKey = Dictionary(specs.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var defaultsCache: [String: UserDefaults] = [:]

        for prefKey in updates.keys.sorted() {
            let jsonVal = updates[prefKey]!
            guard let spec = specByKey[prefKey] else {
                errors.append("app_preferences.\(prefKey): unknown Settings.bundle preference key.")
                continue
            }
            if spec.type == "PSTitleValueSpecifier" {
                errors.append("app_preferences.\(prefKey): PSTitleValueSpecifier is read-only.")
                continue
            }
            let defaults: UserDefaults
            if let cached = defaultsCache[spec.suiteName] {
                defaults = cached
            } else if let created = UserDefaults()._init(withSuiteName: spec.suiteName, container: containerURL) {
                defaultsCache[spec.suiteName] = created
                defaults = created
            } else {
                errors.append("app_preferences.\(prefKey): failed to open UserDefaults store for suite '\(spec.suiteName)'.")
                continue
            }

            let beforeObj = defaults.object(forKey: prefKey)
            let beforeDesc = beforeObj.map(formatPreferenceValue) ?? "(default)"

            if case .null = jsonVal {
                if beforeObj == nil {
                    unchanged.append("app_preferences.\(prefKey): (default)")
                } else {
                    defaults.removeObject(forKey: prefKey)
                    changes.append("app_preferences.\(prefKey): \(beforeDesc) -> (default)")
                }
                continue
            }

            let resolvedObj: Any?
            switch spec.type {
            case "PSToggleSwitchSpecifier":
                if let b = jsonVal.boolValue {
                    if b {
                        resolvedObj = spec.trueValue ?? true
                    } else {
                        resolvedObj = spec.falseValue ?? false
                    }
                } else {
                    let candidate = jsonVal.toFoundationObject()
                    if let tv = spec.trueValue, preferenceValuesEqual(candidate, tv) {
                        resolvedObj = tv
                    } else if let fv = spec.falseValue, preferenceValuesEqual(candidate, fv) {
                        resolvedObj = fv
                    } else {
                        errors.append("app_preferences.\(prefKey): expected boolean for PSToggleSwitchSpecifier.")
                        continue
                    }
                }

            case "PSTextFieldSpecifier":
                if let s = jsonVal.stringValue {
                    resolvedObj = s
                } else if let i = jsonVal.intValue {
                    resolvedObj = String(i)
                } else if let d = jsonVal.doubleValue {
                    resolvedObj = String(d)
                } else {
                    errors.append("app_preferences.\(prefKey): expected string for PSTextFieldSpecifier.")
                    continue
                }

            case "PSSliderSpecifier":
                guard let d = jsonVal.doubleValue, d.isFinite else {
                    errors.append("app_preferences.\(prefKey): expected numeric value for PSSliderSpecifier.")
                    continue
                }
                let f = Float(d)
                if let minV = spec.minimumValue, f < minV {
                    errors.append("app_preferences.\(prefKey): value \(f) is below minimum \(minV).")
                    continue
                }
                if let maxV = spec.maximumValue, f > maxV {
                    errors.append("app_preferences.\(prefKey): value \(f) exceeds maximum \(maxV).")
                    continue
                }
                resolvedObj = f

            case "PSMultiValueSpecifier", "PSRadioGroupSpecifier":
                guard let allowed = spec.values, !allowed.isEmpty else {
                    resolvedObj = jsonVal.toFoundationObject()
                    break
                }
                let candidate = jsonVal.toFoundationObject()
                if let direct = allowed.first(where: { preferenceValuesEqual(candidate, $0) }) {
                    resolvedObj = direct
                } else if let strCandidate = jsonVal.stringValue,
                          let titles = spec.titles,
                          let idx = titles.firstIndex(where: { $0.caseInsensitiveCompare(strCandidate) == .orderedSame }),
                          idx < allowed.count {
                    resolvedObj = allowed[idx]
                } else if let strCandidate = jsonVal.stringValue,
                          let strMatch = allowed.first(where: { formatPreferenceValue($0).caseInsensitiveCompare(strCandidate) == .orderedSame }) {
                    resolvedObj = strMatch
                } else {
                    let allowedDesc = allowed.map(formatPreferenceValue).joined(separator: ", ")
                    errors.append("app_preferences.\(prefKey): invalid value. Allowed: [\(allowedDesc)].")
                    continue
                }

            default:
                resolvedObj = jsonVal.toFoundationObject()
            }

            guard let valueToWrite = resolvedObj else { continue }
            if let beforeObj, preferenceValuesEqual(beforeObj, valueToWrite) {
                unchanged.append("app_preferences.\(prefKey): \(formatPreferenceValue(valueToWrite))")
            } else {
                defaults.set(valueToWrite, forKey: prefKey)
                changes.append("app_preferences.\(prefKey): \(beforeDesc) -> \(formatPreferenceValue(valueToWrite))")
            }
        }
    }

    private static func preferenceValuesEqual(_ lhs: Any, _ rhs: Any) -> Bool {
        if let l = lhs as? NSObject, let r = rhs as? NSObject {
            return l.isEqual(r)
        }
        return String(describing: lhs) == String(describing: rhs)
    }

    private static func formatPreferenceValue(_ value: Any) -> String {
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        if let str = value as? String {
            return "\"\(str)\""
        }
        return String(describing: value)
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
