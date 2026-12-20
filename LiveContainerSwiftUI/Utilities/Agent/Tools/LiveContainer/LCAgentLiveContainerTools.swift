//
//  LCAgentLiveContainerTools.swift
//  LiveContainerSwiftUI
//
//  Core LiveContainer tool enum, definitions, top-level dispatcher, and shared security/container helpers.
//

import Foundation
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
    enum ToolResolution<T: Sendable>: Sendable {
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
                        "replace_existing": prop("boolean", "Default false installs a separate copy. True replaces an existing app with the same bundle ID and requires confirm=true."),
                        "confirm": prop("boolean", "Set only after the user explicitly approves replacement.")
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

    /// Resolves a local file or `.app` bundle strictly inside Documents/, StudioProjects/, AppGroup/, or tmp/.
    static func resolveAllowedLocalArtifactPath(_ rawPath: String) -> ToolResolution<URL> {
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

    @MainActor
    static func matchContainer(in containers: [LCContainer], query: String) -> LCContainer? {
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
    static func appNotFoundOutcome(model: SharedModel, bundleId: String, name: String) -> LCAgentToolExecutionOutcome {
        let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
        return errorOutcome(
            "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample.isEmpty ? "(none)" : sample)"
        )
    }

    @MainActor
    static func containerNotFoundOutcome(app: LCAppModel, query: String) -> LCAgentToolExecutionOutcome {
        let list = app.uiContainers.map { "\($0.name) [\($0.folderName)]" }.joined(separator: ", ")
        return errorOutcome(
            "Container '\(query)' was not found on '\(app.displayName)'. Available containers: \(list.isEmpty ? "(none)" : list)"
        )
    }

    static func isSafeSingleComponent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed == value
            && trimmed != "."
            && trimmed != ".."
            && !trimmed.contains("/")
            && !trimmed.contains("\\")
            && !trimmed.contains("\0")
    }

    static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func formatDate(_ date: Date?) -> String {
        guard let date else { return "never" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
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
