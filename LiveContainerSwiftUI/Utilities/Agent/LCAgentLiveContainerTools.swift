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

import Foundation
import UIKit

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
                            "description": .string("Key-value map of settings to update. Supported keys: tweak_folder (string or null/'none'), dont_inject_tweak_loader (bool), dont_load_tweak_loader (bool), export_tweak_symbols_globally (bool), dont_sign (bool), use_lc_bundle_id (bool), hide_live_container (bool), spoof_sdk_version (bool), fix_file_picker_new (bool), do_symlink_inbox (bool), fix_local_notification (bool), fix_background_task_identifiers (bool), selected_language (string), orientation_lock ('disabled'|'landscape'|'portrait'), multitask_mode ('default'|'no'|'yes'), is_jit_needed (bool), helper_processes_support (bool), classic_mode (bool), debug_mode_enabled (bool), auto_clean_cache_on_launch (bool), remark (string).")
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
                description: "List all currently running Multitask guest apps across Virtual Windows (MultitaskDockManager) and Native Windows (MultitaskWindowManager), including PID, bundle ID, container UUID, and window state.",
                inputSchema: schema(properties: [:], required: [])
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
                        "delete_data": prop("boolean", "Also delete bound local data containers, Keychain entries, and WebKit stores (default true)."),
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
                description: "Manage LiveContainer app data containers: create, select active, set default, clear data, delete container, or clean up unused orphan folders. Destructive actions ('clear_data', 'delete', 'cleanup_unused') require confirm=true.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["create", "select", "set_default", "clear_data", "delete", "cleanup_unused"], "Container management action."),
                        "bundle_id": prop("string", "Bundle identifier of the target app (not required for cleanup_unused)."),
                        "name": prop("string", "Display name of the target app (used if bundle_id is omitted)."),
                        "container_folder_name": prop("string", "Container folderName UUID or display name for select/set_default/clear_data/delete."),
                        "container_name": prop("string", "Friendly display name for a newly created container ('create')."),
                        "wipe_keychain": prop("boolean", "When true with 'clear_data', also removes Keychain items for that container (default false)."),
                        "confirm": prop("boolean", "Must be true for destructive actions ('clear_data', 'delete', 'cleanup_unused').")
                    ],
                    required: ["action"]
                )
            ),
            LCAgentToolDefinition(
                name: "app_clear_cache",
                description: "Clear caches, temporary files, and generated icon caches for a single app, all installed apps, LiveContainer temp directory, or everything, reporting exact item counts and storage freed.",
                inputSchema: schema(
                    properties: [
                        "scope": enumProp(["app", "all_apps", "temp", "all"], "Cleanup scope: 'app', 'all_apps', 'temp', or 'all'."),
                        "bundle_id": prop("string", "Target app bundle ID (required when scope='app')."),
                        "name": prop("string", "Target app display name (used if bundle_id omitted when scope='app').")
                    ],
                    required: ["scope"]
                )
            ),
            LCAgentToolDefinition(
                name: "app_write_data_file",
                description: "Write a UTF-8 text, JSON, or XML plist file strictly inside an installed app's data container (blocks LCContainerInfo.plist and enforces canonical sandbox containment).",
                inputSchema: schema(
                    properties: [
                        "bundle_id": prop("string", "Bundle identifier or folder name of the installed app."),
                        "name": prop("string", "Display name of the installed app (used if bundle_id is omitted)."),
                        "path": prop("string", "Relative file path inside the app's data container (e.g., 'Documents/settings.json')."),
                        "content": prop("string", "Full UTF-8 text content to write."),
                        "container_folder_name": prop("string", "Optional container folderName/name (defaults to active selected container).")
                    ],
                    required: ["path", "content"]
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
                description: "List tweak folders, .dylib tweaks, and .framework bundles in LiveContainer's Tweaks directory, including enabled state, disk size, code signature validity, and assigned apps.",
                inputSchema: schema(
                    properties: [
                        "folder": prop("string", "Optional tweak subfolder name inside Tweaks/ to inspect specifically.")
                    ],
                    required: []
                )
            ),
            LCAgentToolDefinition(
                name: "tweak_manage",
                description: "Manage LiveContainer tweaks: create folders, assign tweak folders to apps, enable/disable tweaks or folders, force code-sign a folder, install a local tweak (.dylib/.framework/.deb/.zip), or delete tweaks/folders (protects TweakLoader.dylib & TweakInfo.plist; delete requires confirm=true).",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["create_folder", "assign_to_app", "enable", "disable", "sign_folder", "install_local", "delete"], "Tweak management action."),
                        "folder": prop("string", "Tweak subfolder name inside Tweaks/ (omit for global Tweaks/ root; pass '' or 'none' with assign_to_app to unassign)."),
                        "name": prop("string", "Specific tweak file/framework/folder name for enable/disable/delete (or folder name for create_folder)."),
                        "bundle_id": prop("string", "App bundle ID for 'assign_to_app'."),
                        "app_name": prop("string", "App display name for 'assign_to_app' (used if bundle_id is omitted)."),
                        "path": prop("string", "Local file path inside Documents/, StudioProjects/, AppGroup/, or tmp/ for 'install_local'."),
                        "confirm": prop("boolean", "Must be true for destructive 'delete' action.")
                    ],
                    required: ["action"]
                )
            ),

            // 6. AltStore / SideStore sources & download queue
            LCAgentToolDefinition(
                name: "sources_manage",
                description: "Manage AltStore/SideStore app sources in LiveContainer: list sources, search apps across sources, inspect available app updates, refresh all sources, add a source URL, or remove a source.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["list", "search", "updates", "refresh", "add", "remove"], "Sources action."),
                        "query": prop("string", "Search query string (required for 'search')."),
                        "url": prop("string", "Source repository URL (required for 'add' and 'remove').")
                    ],
                    required: ["action"]
                )
            ),
            LCAgentToolDefinition(
                name: "downloads_manage",
                description: "Inspect and control LiveContainer's background download & install queue: list tasks, enqueue IPA or tweak downloads, enqueue app updates, pause, resume, cancel, retry, or clear completed tasks.",
                inputSchema: schema(
                    properties: [
                        "action": enumProp(["list", "download_ipa", "download_tweak", "update_app", "update_all", "pause", "resume", "cancel", "retry", "clear_completed"], "Download queue action."),
                        "url": prop("string", "HTTP/HTTPS download URL (for 'download_ipa' or 'download_tweak')."),
                        "display_name": prop("string", "Optional display label for the download task."),
                        "bundle_id": prop("string", "Target app bundle ID (for 'update_app' or in-place 'download_ipa' replacement)."),
                        "tweak_folder": prop("string", "Optional destination subfolder inside Tweaks/ for 'download_tweak' (defaults to global Tweaks/)."),
                        "task_id": prop("string", "Download task UUID (or UUID prefix) for 'pause', 'resume', 'cancel', or 'retry'.")
                    ],
                    required: ["action"]
                )
            ),

            // 7. System, certificate & storage diagnostics
            LCAgentToolDefinition(
                name: "livecontainer_diagnostics",
                description: "Run LiveContainer system diagnostics: version, store, primary/secondary status, JIT-less & signing certificate status (optional live OCSP validation), multitask mode & running count, and optional full storage breakdown.",
                inputSchema: schema(
                    properties: [
                        "validate_cert": prop("boolean", "Perform live certificate validation via LCUtils.validateCertificate (default false)."),
                        "include_storage": prop("boolean", "Compute full LiveContainer storage breakdown via LCStorageManagementModel (default true).")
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
            return await executeListRunningApps()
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
            let url: URL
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
        let installationDate: Date?
        let lastLaunched: Date?
        let autoCleanTotalBytesSaved: Int64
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

        let snapshotResult: ToolResolution<AppDetailsSnapshot> = await MainActor.run {
            let model = DataManager.shared.model
            guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                return .failure(appNotFoundOutcome(model: model, bundleId: bundleId, name: name))
            }

            let info = app.appInfo
            let runningInMultitask = app.uiContainers.contains { MultitaskManager.isUsing(container: $0.folderName) }
            let schemes = (info.urlSchemes() as? [String]) ?? []
            let extensions = info.appExtensionNames()
            let defaultFolder = app.uiDefaultDataFolder ?? info.dataUUID
            let selectedFolder = app.uiSelectedContainer?.folderName

            let containers: [AppDetailsSnapshot.ContainerSnap] = app.uiContainers.map { c in
                AppDetailsSnapshot.ContainerSnap(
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
                    url: c.containerURL
                )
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
                "  - helper_processes_support: \(app.uiHelperProcessesSupport)",
                "  - classic_mode: \(app.uiClassicMode)",
                "  - debug_mode_enabled: \(app.uiDebugModeEnabled)",
                "  - auto_clean_cache_on_launch: \(app.uiAutoCleanCacheOnLaunch)",
                "  - remark: \(app.uiRemark.isEmpty ? "(none)" : app.uiRemark)"
            ]

            let rawSource: String? = info.sourceURL
            let cleanSource = (rawSource?.isEmpty == false) ? rawSource : nil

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
                installationDate: info.installationDate,
                lastLaunched: info.lastLaunched,
                autoCleanTotalBytesSaved: info.autoCleanTotalBytesSaved,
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

        let storageReport: (bundleBytes: Int64, dataBytes: Int64, cacheBytes: Int64, perContainerBytes: [String: (total: Int64, cache: Int64)]) =
            await Task.detached(priority: .userInitiated) {
                let targets = snap.containers.map {
                    LCAppContainerTarget(url: $0.url, needsSecurityScope: $0.isExternal)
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
                    let accessed = c.isExternal ? c.url.startAccessingSecurityScopedResource() : false
                    defer { if accessed { c.url.stopAccessingSecurityScopedResource() } }
                    let cTotal = (try? lcCalculateItemSize(at: c.url)) ?? 0
                    let cCache = ((try? lcCalculateItemSize(at: c.url.appendingPathComponent("Library/Caches", isDirectory: true))) ?? 0)
                        + ((try? lcCalculateItemSize(at: c.url.appendingPathComponent("tmp", isDirectory: true))) ?? 0)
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
            "- storage: total=\(formatBytes(storageReport.bundleBytes + storageReport.dataBytes)) (bundle=\(formatBytes(storageReport.bundleBytes)), data=\(formatBytes(storageReport.dataBytes)), clearable_cache_tmp=\(formatBytes(storageReport.cacheBytes)))",
            "- dates: installed=\(formatDate(snap.installationDate)), lastLaunched=\(formatDate(snap.lastLaunched))",
            "- auto_clean_saved_total: \(formatBytes(snap.autoCleanTotalBytesSaved))"
        ]
        if let src = snap.sourceURL {
            lines.append("- source_url: \(src)")
        }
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
                let sizes = storageReport.perContainerBytes[c.folderName] ?? (0, 0)
                let badgeStr = badges.isEmpty ? "" : " [\(badges.joined(separator: ", "))]"
                lines.append("  - \(c.name) | folder=\(c.folderName) | keychainGroup=\(c.keychainGroupId) | size=\(formatBytes(sizes.total)) (cache=\(formatBytes(sizes.cache)))\(badgeStr)")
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

        var changes: [String] = []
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
                    app.uiTweakFolder = nil
                    changes.append("tweak_folder: \(before) -> (none)")
                } else if let str = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    if str.isEmpty || str.lowercased() == "none" {
                        app.uiTweakFolder = nil
                        changes.append("tweak_folder: \(before) -> (none)")
                    } else if !isSafeSingleComponent(str) {
                        errors.append("tweak_folder: invalid folder name '\(str)'.")
                    } else {
                        let folderURL = LCPath.tweakPath.appendingPathComponent(str, isDirectory: true)
                        var isDir: ObjCBool = false
                        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
                            errors.append("tweak_folder: folder '\(str)' does not exist under Tweaks/. Create it first with tweak_manage(action: 'create_folder').")
                            continue
                        }
                        app.uiTweakFolder = str
                        changes.append("tweak_folder: \(before) -> \(str)")
                    }
                } else {
                    errors.append("tweak_folder: expected string or null.")
                }

            case "dont_inject_tweak_loader":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDontInjectTweakLoader, set: { app.uiDontInjectTweakLoader = $0 }, changes: &changes, errors: &errors)
            case "dont_load_tweak_loader":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDontLoadTweakLoader, set: { app.uiDontLoadTweakLoader = $0 }, changes: &changes, errors: &errors)
            case "export_tweak_symbols_globally":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiExportTweakSymbolsGlobally, set: { app.uiExportTweakSymbolsGlobally = $0 }, changes: &changes, errors: &errors)
            case "dont_sign":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDontSign, set: { app.uiDontSign = $0 }, changes: &changes, errors: &errors)
            case "use_lc_bundle_id":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiUseLCBundleId, set: { app.uiUseLCBundleId = $0 }, changes: &changes, errors: &errors)
            case "hide_live_container":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiHideLiveContainer, set: { app.uiHideLiveContainer = $0 }, changes: &changes, errors: &errors)
            case "spoof_sdk_version":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiSpoofSDKVersion, set: { app.uiSpoofSDKVersion = $0 }, changes: &changes, errors: &errors)
            case "fix_file_picker_new":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiFixFilePickerNew, set: { app.uiFixFilePickerNew = $0 }, changes: &changes, errors: &errors)
            case "do_symlink_inbox":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDoSymlinkInbox, set: { app.uiDoSymlinkInbox = $0 }, changes: &changes, errors: &errors)
            case "fix_local_notification":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiFixLocalNotification, set: { app.uiFixLocalNotification = $0 }, changes: &changes, errors: &errors)
            case "fix_background_task_identifiers":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiFixBackgroundTaskIdentifiers, set: { app.uiFixBackgroundTaskIdentifiers = $0 }, changes: &changes, errors: &errors)
            case "is_jit_needed", "jit_needed":
                if app.uiIs32bit {
                    warnings.append("is_jit_needed: ignored for 32-bit apps (JIT is managed automatically).")
                    continue
                }
                applyBoolSetting(key: "is_jit_needed", value: value, current: app.uiIsJITNeeded, set: { app.uiIsJITNeeded = $0 }, changes: &changes, errors: &errors)
            case "helper_processes_support":
                if app.uiIs32bit {
                    warnings.append("helper_processes_support: not applicable to 32-bit apps.")
                    continue
                }
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiHelperProcessesSupport, set: { app.uiHelperProcessesSupport = $0 }, changes: &changes, errors: &errors)
            case "classic_mode":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiClassicMode, set: { app.uiClassicMode = $0 }, changes: &changes, errors: &errors)
            case "debug_mode_enabled":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiDebugModeEnabled, set: { app.uiDebugModeEnabled = $0 }, changes: &changes, errors: &errors)
            case "auto_clean_cache_on_launch":
                applyBoolSetting(key: normalizedKey, value: value, current: app.uiAutoCleanCacheOnLaunch, set: { app.uiAutoCleanCacheOnLaunch = $0 }, changes: &changes, errors: &errors)

            case "selected_language":
                if case .null = value {
                    let before = app.uiSelectedLanguage.isEmpty ? "auto" : app.uiSelectedLanguage
                    app.uiSelectedLanguage = ""
                    changes.append("selected_language: \(before) -> auto")
                } else if let str = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
                    let resolved = str.lowercased() == "auto" ? "" : str
                    let before = app.uiSelectedLanguage.isEmpty ? "auto" : app.uiSelectedLanguage
                    app.uiSelectedLanguage = resolved
                    changes.append("selected_language: \(before) -> \(resolved.isEmpty ? "auto" : resolved)")
                } else {
                    errors.append("selected_language: expected string (language code or ''/'auto').")
                }

            case "remark":
                if case .null = value {
                    let before = app.uiRemark
                    app.uiRemark = ""
                    changes.append("remark: '\(before)' -> ''")
                } else if let str = value.stringValue {
                    let before = app.uiRemark
                    app.uiRemark = str
                    changes.append("remark: '\(before)' -> '\(str)'")
                } else {
                    errors.append("remark: expected string.")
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
                app.uiOrientationLock = parsed
                changes.append("orientation_lock: \(before) -> \(orientationLockName(parsed))")

            case "multitask_mode", "multitask_specified", "is_multitask_mode_specified", "is_multitask_mode_specificed":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
                    errors.append("multitask_mode: expected 'default', 'no', or 'yes'.")
                    continue
                }
                let parsed: MultitaskSpecified?
                switch raw {
                case "default": parsed = .default
                case "no", "false", "fullscreen": parsed = .no
                case "yes", "true", "multitask": parsed = .yes
                default: parsed = nil
                }
                guard let parsed else {
                    errors.append("multitask_mode: invalid value '\(raw)' (allowed: default, no, yes).")
                    continue
                }
                let before = multitaskSpecifiedName(app.uiIsMultitaskModeSpecificed)
                app.uiIsMultitaskModeSpecificed = parsed
                changes.append("multitask_mode: \(before) -> \(multitaskSpecifiedName(parsed))")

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
        let modeLabel: String
        switch modeRaw {
        case "", "multitask":
            multitaskOverride = true
            modeLabel = "Multitask"
        case "fullscreen":
            multitaskOverride = false
            modeLabel = "Fullscreen"
        case "default":
            multitaskOverride = nil
            modeLabel = "Default"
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

        var resolvedContainerFolder: String? = nil
        if !containerArg.isEmpty {
            guard let matched = matchContainer(in: app.uiContainers, query: containerArg) else {
                let available = app.uiContainers.map { "\($0.name) [\($0.folderName)]" }.joined(separator: ", ")
                return errorOutcome("Container '\(containerArg)' not found on '\(app.displayName)'. Available: \(available.isEmpty ? "(none)" : available)")
            }
            resolvedContainerFolder = matched.folderName
        }

        progressHandler?("Launching \(app.displayName)…", "\(modeLabel) mode")

        do {
            try await app.runApp(
                multitask: multitaskOverride,
                containerFolderName: resolvedContainerFolder,
                bundleIdOverride: nil,
                urlStr: urlStr.isEmpty ? nil : urlStr,
                forceJIT: forceJIT
            )
            let activeContainer = resolvedContainerFolder ?? app.uiSelectedContainer?.folderName ?? "(auto)"
            var note = "Launched '\(app.displayName)' (\(app.bundleIdentifier)) in \(modeLabel) mode (container: \(activeContainer))."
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
    private static func executeListRunningApps() async -> LCAgentToolExecutionOutcome {
        let dockApps = MultitaskDockManager.shared.apps
        let nativeDict = MultitaskWindowManager.appDict
        let isMultitasking = MultitaskManager.isMultitasking()
        let debugApp = DataManager.shared.model.activeDebugApp

        var lines: [String] = []
        var seenUUIDs = Set<String>()

        for dockApp in dockApps {
            seenUUIDs.insert(dockApp.appUUID)
            let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController
            let sceneVC = decoratedVC?.appSceneVC
            let pid = sceneVC?.pid ?? 0
            let running = sceneVC?.isAppRunning ?? false
            let bundleId = sceneVC?.bundleId ?? dockApp.appInfo?.bundleIdentifier() ?? "unknown"
            let dataUUID = sceneVC?.dataUUID ?? dockApp.appUUID
            let isMaximized = decoratedVC?.isMaximized ?? false
            let isMinimized = (dockApp.view?.isHidden ?? false) || ((dockApp.view?.alpha ?? 1.0) < 0.1)
            let windowState = isMinimized ? "minimized" : (isMaximized ? "maximized" : "floating")
            lines.append("- [virtual] \(dockApp.appName) | bundleId=\(bundleId) | dataUUID=\(dataUUID) | pid=\(pid) | running=\(running) | window=\(windowState)")
        }

        for (_, info) in nativeDict.sorted(by: { $0.value.displayName.localizedCaseInsensitiveCompare($1.value.displayName) == .orderedAscending }) {
            guard !seenUUIDs.contains(info.dataUUID) else { continue }
            seenUUIDs.insert(info.dataUUID)
            lines.append("- [native] \(info.displayName) | bundleId=\(info.bundleId) | dataUUID=\(info.dataUUID) | window=native_scene")
        }

        if lines.isEmpty {
            var emptyMsg = "No Multitask guest apps are currently running (isMultitasking=\(isMultitasking))."
            if let debugApp {
                emptyMsg += "\nActive Debug Studio app: \(debugApp.displayName) (\(debugApp.bundleIdentifier))."
            }
            return LCAgentToolExecutionOutcome(content: emptyMsg)
        }

        var header = "Running Multitask guest apps (\(lines.count), isMultitasking=\(isMultitasking)):"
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

        if action == "minimize_all" {
            let count = dockManager.apps.count
            dockManager.minimizeAllWindows(except: nil)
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

        // 1. Try Virtual Window (MultitaskDockManager)
        let matchedDockApp = dockManager.apps.first { dockApp in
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
                return errorOutcome("'\(nativeInfo.displayName)' is running in a native iOS/iPadOS scene window; close it from the system App Switcher or window close control.")
            default:
                break
            }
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
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide either 'bundle_id' or 'name' to uninstall an app.")
        }

        let model = DataManager.shared.model
        guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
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

        if deleteData {
            for container in containers {
                let dataUUID = container.folderName
                if container.storageBookMark != nil {
                    skippedExternal.append("\(container.name) [\(dataUUID)]")
                } else {
                    let dataURL = LCPath.dataPath.appendingPathComponent(dataUUID)
                    if fm.fileExists(atPath: dataURL.path) {
                        try? fm.removeItem(at: dataURL)
                    }
                    removedContainers.append("\(container.name) [\(dataUUID)]")
                }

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
                lines.append("- external bookmark containers left untouched on disk: \(skippedExternal.joined(separator: ", "))")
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
            let tweakNote = app.uiTweakFolder.map { " + tweak folder '\($0)' & global tweaks" } ?? " + global tweaks"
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
            let url: URL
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
                let entries = app.uiContainers.map { c in
                    ContainerListAppSnap.Entry(
                        folderName: c.folderName,
                        name: c.name,
                        isDefault: c.folderName == defaultFolder,
                        isSelected: c.folderName == selectedFolder,
                        isShared: c.isShared,
                        isExternal: c.storageBookMark != nil,
                        keychainGroupId: c.keychainGroupId,
                        inUseMultitask: MultitaskManager.isUsing(container: c.folderName),
                        inUseOtherLC: LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName),
                        url: c.containerURL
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

        let output: String = await Task.detached(priority: .userInitiated) {
            var lines: [String] = []

            for app in appSnaps {
                lines.append("App: \(app.displayName) (\(app.bundleId)) — \(app.entries.count) container(s)")
                if app.entries.isEmpty {
                    lines.append("  (no containers)")
                } else {
                    for c in app.entries {
                        let accessed = c.isExternal ? c.url.startAccessingSecurityScopedResource() : false
                        let bytes = (try? lcCalculateItemSize(at: c.url)) ?? 0
                        if accessed { c.url.stopAccessingSecurityScopedResource() }
                        var tags: [String] = []
                        if c.isDefault { tags.append("DEFAULT") }
                        if c.isSelected { tags.append("SELECTED") }
                        if c.isShared { tags.append("SHARED") }
                        if c.isExternal { tags.append("EXTERNAL") }
                        if c.inUseMultitask { tags.append("RUNNING") }
                        if let lc = c.inUseOtherLC { tags.append("IN_USE(\(lc))") }
                        let tagStr = tags.isEmpty ? "" : " [\(tags.joined(separator: ", "))]"
                        lines.append("  - \(c.name) | folder=\(c.folderName) | size=\(Self.formatBytes(bytes)) | keychainGroup=\(c.keychainGroupId)\(tagStr)")
                    }
                }
            }

            if includeUnused {
                let fm = FileManager.default
                let privateFolders = (try? fm.contentsOfDirectory(
                    at: LCPath.dataPath,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles]
                )) ?? []

                var orphans: [(name: String, size: Int64, hint: String)] = []
                for url in privateFolders {
                    let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                    guard isDir else { continue }
                    let folderName = url.lastPathComponent
                    guard !allBoundFolders.contains(folderName) else { continue }
                    let bytes = (try? lcCalculateItemSize(at: url)) ?? 0
                    var hint = ""
                    if let plist = NSDictionary(contentsOf: url.appendingPathComponent("LCContainerInfo.plist")) as? [String: Any] {
                        let origApp = plist["appIdentifier"] as? String ?? ""
                        let label = plist["name"] as? String ?? ""
                        if !origApp.isEmpty || !label.isEmpty {
                            hint = " (formerly: \(label.isEmpty ? origApp : "\(label) / \(origApp)"))"
                        }
                    }
                    orphans.append((folderName, bytes, hint))
                }
                orphans.sort { $0.size > $1.size }

                lines.append("")
                lines.append("Unused / Orphan Data Folders in Data/Application (\(orphans.count)):")
                if orphans.isEmpty {
                    lines.append("  (none)")
                } else {
                    for o in orphans.prefix(50) {
                        lines.append("  - \(o.name) | size=\(Self.formatBytes(o.size))\(o.hint)")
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

    @MainActor
    private static func executeAppManageContainer(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let allowed: Set<String> = ["create", "select", "set_default", "clear_data", "delete", "cleanup_unused"]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: create, select, set_default, clear_data, delete, cleanup_unused.")
        }

        let confirm = args["confirm"]?.boolValue ?? false
        let model = DataManager.shared.model

        // cleanup_unused does not require a specific app.
        if action == "cleanup_unused" {
            guard confirm else {
                return errorOutcome("Safety guard: 'cleanup_unused' deletes orphan data folders, Keychain items, and WebKit stores. Confirm with ask_user first and pass confirm=true.")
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

            let fm = FileManager.default
            let entries = (try? fm.contentsOfDirectory(
                at: LCPath.dataPath,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []

            var deletedCount = 0
            var skippedInUse: [String] = []
            var freedBytes: Int64 = 0

            for url in entries {
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDir else { continue }
                let folderName = url.lastPathComponent
                guard !boundFolders.contains(folderName) else { continue }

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
                let wipeEntireGroup = keychainGroupId > 0
                    && LCContainer.isKeychainGroupIdUnique(keychainGroupId, forFolderName: folderName)

                do {
                    try fm.removeItem(at: url)
                    LCUtils.removeAppKeychain(
                        dataUUID: folderName,
                        keychainGroupId: keychainGroupId,
                        wipeEntireGroup: wipeEntireGroup
                    )
                    LCSharedUtils.removeWebKitDataStore(forContainerUUID: folderName)
                    let tmpSubdir = fm.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
                    if fm.fileExists(atPath: tmpSubdir.path) {
                        try? fm.removeItem(at: tmpSubdir)
                    }
                    model.appDataFolderNames.removeAll { $0 == folderName }
                    deletedCount += 1
                    freedBytes += size
                } catch {
                    return errorOutcome("Stopped while removing unused container '\(folderName)': \(error.localizedDescription)")
                }
            }

            var msg = deletedCount == 0
                ? "No unused orphan data folders were found to clean up."
                : "Deleted \(deletedCount) unused orphan container folder(s), freed \(formatBytes(freedBytes))."
            if !skippedInUse.isEmpty {
                msg += "\nSkipped active/in-use folder(s): \(skippedInUse.joined(separator: ", "))"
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

            let wipeKeychain = args["wipe_keychain"]?.boolValue ?? false
            let containerURL = container.containerURL
            let needsScope = container.storageBookMark != nil
            let folderName = container.folderName

            do {
                let (removedCount, freedBytes): (Int, Int64) = try await Task.detached(priority: .userInitiated) {
                    let accessed = needsScope ? containerURL.startAccessingSecurityScopedResource() : false
                    defer { if accessed { containerURL.stopAccessingSecurityScopedResource() } }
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
                }.value

                LCSharedUtils.removeWebKitDataStore(forContainerUUID: folderName)
                if wipeKeychain {
                    let isUnique = LCContainer.isKeychainGroupIdUnique(container.keychainGroupId, forFolderName: folderName)
                    LCUtils.removeAppKeychain(
                        dataUUID: folderName,
                        keychainGroupId: container.keychainGroupId,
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
            let freedBytes = (try? lcCalculateItemSize(at: containerURL)) ?? 0

            do {
                if FileManager.default.fileExists(atPath: containerURL.path) {
                    try FileManager.default.removeItem(at: containerURL)
                }
            } catch {
                return errorOutcome("Failed to delete container '\(container.name)': \(error.localizedDescription)")
            }

            let isUnique = LCContainer.isKeychainGroupIdUnique(container.keychainGroupId, forFolderName: folderName)
            LCUtils.removeAppKeychain(
                dataUUID: folderName,
                keychainGroupId: container.keychainGroupId,
                wipeEntireGroup: isUnique
            )
            LCSharedUtils.removeWebKitDataStore(forContainerUUID: folderName)
            let tmpSubdir = FileManager.default.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
            try? FileManager.default.removeItem(at: tmpSubdir)

            // Unbind mirroring LCAppSettingsView.unbindContainer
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
        let targets: [LCAppContainerTarget]
    }

    private static func executeAppClearCache(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let scope = trimmedArg(args, "scope").lowercased()
        guard ["app", "all_apps", "temp", "all"].contains(scope) else {
            return errorOutcome("Invalid scope '\(scope)'. Allowed: app, all_apps, temp, all.")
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
                let targets = app.uiContainers.compactMap { c -> LCAppContainerTarget? in
                    guard !MultitaskManager.isUsing(container: c.folderName),
                          LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName) == nil else {
                        return nil
                    }
                    return LCAppContainerTarget(url: c.containerURL, needsSecurityScope: c.storageBookMark != nil)
                }
                return .success((app, CacheCleanupAppSnap(displayName: app.displayName, bundlePath: bundlePath, targets: targets)))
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

            await MainActor.run {
                progressHandler?("Clearing cache…", snap.displayName)
            }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try lcClearAppCacheAndTemp(bundlePath: snap.bundlePath, containerTargets: snap.targets)
                }.value

                await MainActor.run {
                    app.appInfo.clearIconCache()
                    if result.removedBytes > 0 {
                        app.appInfo.recordAutoClean(withBytesSaved: result.removedBytes)
                    }
                }
                return LCAgentToolExecutionOutcome(
                    content: result.removedItemCount > 0
                        ? "Cleared \(result.removedItemCount) cache/temp item(s) for '\(snap.displayName)', freed \(formatBytes(result.removedBytes)) (\(formatMB(result.removedBytes)))."
                        : "No clearable cache or temp files were found for '\(snap.displayName)'."
                )
            } catch {
                return errorOutcome("Failed to clear cache for '\(snap.displayName)': \(error.localizedDescription)")
            }

        case "all_apps", "all":
            let (appPairs, activeDownloadCount, activeContainers): ([(LCAppModel, CacheCleanupAppSnap)], Int, Set<String>) = await MainActor.run {
                let model = DataManager.shared.model
                var seen = Set<ObjectIdentifier>()
                let pool = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
                var pairs: [(LCAppModel, CacheCleanupAppSnap)] = []
                var runningContainers = Set<String>()

                for app in pool where seen.insert(ObjectIdentifier(app)).inserted {
                    guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else { continue }
                    var targets: [LCAppContainerTarget] = []
                    for c in app.uiContainers {
                        if MultitaskManager.isUsing(container: c.folderName)
                            || LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName) != nil {
                            runningContainers.insert(c.folderName)
                            continue
                        }
                        targets.append(LCAppContainerTarget(url: c.containerURL, needsSecurityScope: c.storageBookMark != nil))
                    }
                    pairs.append((app, CacheCleanupAppSnap(displayName: app.displayName, bundlePath: bundlePath, targets: targets)))
                }
                return (pairs, LCDownloadManager.shared.activeCount, runningContainers)
            }

            var totalItems = 0
            var totalBytes: Int64 = 0
            var cleanedApps = 0

            for (index, pair) in appPairs.enumerated() {
                let (app, snap) = pair
                await MainActor.run {
                    progressHandler?("Clearing app caches…", "\(index + 1)/\(appPairs.count) · \(snap.displayName)")
                }
                if let res = try? await Task.detached(priority: .userInitiated, operation: {
                    try lcClearAppCacheAndTemp(bundlePath: snap.bundlePath, containerTargets: snap.targets)
                }).value {
                    totalItems += res.removedItemCount
                    totalBytes += res.removedBytes
                    if res.removedItemCount > 0 { cleanedApps += 1 }
                    await MainActor.run {
                        app.appInfo.clearIconCache()
                        if res.removedBytes > 0 {
                            app.appInfo.recordAutoClean(withBytesSaved: res.removedBytes)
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
                    var items = 0
                    var bytes: Int64 = 0
                    let fm = FileManager.default

                    // Clear safe children of tmp/ without deleting the tmp inode itself or active container folders.
                    let tmpCleanup = Self.clearDirectoryChildrenSafely(
                        at: fm.temporaryDirectory,
                        skipNames: activeContainers
                    )
                    items += tmpCleanup.removedItemCount
                    bytes += tmpCleanup.removedBytes

                    // Clear safe children of LiveContainer's Library/Caches.
                    if let cachesDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
                        var skipCaches: Set<String> = ["StudioModuleCache"]
                        if activeDownloadCount > 0 {
                            skipCaches.insert("LCDownloads")
                        }
                        let cacheCleanup = Self.clearDirectoryChildrenSafely(at: cachesDir, skipNames: skipCaches)
                        items += cacheCleanup.removedItemCount
                        bytes += cacheCleanup.removedBytes
                    }
                    return (items, bytes)
                }.value

                totalItems += hostCleanup.0
                totalBytes += hostCleanup.1
                hostSummary = " (including host Caches & tmp: \(hostCleanup.0) item(s), \(formatBytes(hostCleanup.1)))"
            }

            return LCAgentToolExecutionOutcome(
                content: "Cache cleanup (\(scope)) complete across \(appPairs.count) app(s) (\(cleanedApps) had clearable data): removed \(totalItems) item(s), freed \(formatBytes(totalBytes)) (\(formatMB(totalBytes)))\(hostSummary)."
            )

        case "temp":
            let activeContainers: Set<String> = await MainActor.run {
                var running = Set<String>()
                for a in DataManager.shared.model.apps + DataManager.shared.model.hiddenApps {
                    for c in a.uiContainers {
                        if MultitaskManager.isUsing(container: c.folderName)
                            || LCSharedUtils.getContainerUsingLCScheme(withFolderName: c.folderName) != nil {
                            running.insert(c.folderName)
                        }
                    }
                }
                return running
            }
            await MainActor.run {
                progressHandler?("Clearing temporary files…", "LiveContainer tmp/")
            }
            let result = await Task.detached(priority: .userInitiated) {
                Self.clearDirectoryChildrenSafely(
                    at: FileManager.default.temporaryDirectory,
                    skipNames: activeContainers
                )
            }.value

            return LCAgentToolExecutionOutcome(
                content: result.removedItemCount > 0
                    ? "Cleared \(result.removedItemCount) temporary item(s), freed \(formatBytes(result.removedBytes)) (\(formatMB(result.removedBytes)))."
                    : "Temporary directory is already clean (0 items removed)."
            )

        default:
            return errorOutcome("Unsupported cache scope '\(scope)'.")
        }
    }

    // MARK: - 12. app_write_data_file

    private static func executeAppWriteDataFile(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let relPath = trimmedArg(args, "path")
        guard !relPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path'.")
        }
        guard let content = args["content"]?.stringValue else {
            return errorOutcome("Missing required parameter 'content'.")
        }
        if isProtectedContainerRelativePath(relPath) {
            return errorOutcome("Blocked: refusing to overwrite protected LiveContainer metadata file '\(relPath)'.")
        }

        let resolved: ResolvedDataContainer
        switch await resolveTargetDataContainer(args: args) {
        case .success(let target): resolved = target
        case .failure(let err): return err
        }

        return await Task.detached(priority: .userInitiated) {
            let accessed = resolved.needsSecurityScope ? resolved.rootURL.startAccessingSecurityScopedResource() : false
            defer { if accessed { resolved.rootURL.stopAccessingSecurityScopedResource() } }

            do {
                let fileURL = try Self.resolveSafeContainerRelativePath(
                    rootURL: resolved.rootURL,
                    relativePath: relPath,
                    allowEmpty: false
                )
                let fm = FileManager.default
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
                if existed, let oldData = try? Data(contentsOf: verifiedURL), oldData.count <= 512 * 1024,
                   let decoded = String(data: oldData, encoding: .utf8) {
                    oldText = decoded
                } else {
                    oldText = ""
                }

                try content.write(to: verifiedURL, atomically: true, encoding: .utf8)
                let diff = LCAgentCheckpointStore.computeUnifiedDiff(
                    oldText: oldText,
                    newText: content,
                    filePath: relPath
                )
                let verb = existed ? "Updated" : "Created"
                var body = "\(verb) '\(relPath)' in \(resolved.label) for '\(resolved.appName)' (\(content.utf8.count) bytes, +\(diff.addedLines) / -\(diff.removedLines) lines)."
                if !diff.diffPreview.isEmpty {
                    body += "\n\n```diff\n\(diff.diffPreview)\n```"
                }
                return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(body))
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

        return await Task.detached(priority: .userInitiated) {
            let accessed = resolved.needsSecurityScope ? resolved.rootURL.startAccessingSecurityScopedResource() : false
            defer { if accessed { resolved.rootURL.stopAccessingSecurityScopedResource() } }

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
            let baseURL: URL
            if folderArg.isEmpty {
                baseURL = LCPath.tweakPath
            } else {
                let enabledURL = LCPath.tweakPath.appendingPathComponent(folderArg, isDirectory: true)
                let disabledURL = LCPath.tweakPath.appendingPathComponent(folderArg + Self.disabledSuffix, isDirectory: true)
                if fm.fileExists(atPath: enabledURL.path) {
                    baseURL = enabledURL
                } else if fm.fileExists(atPath: disabledURL.path) {
                    baseURL = disabledURL
                } else {
                    return .failure(Self.errorOutcome("Tweak folder '\(folderArg)' was not found in Tweaks/."))
                }
            }

            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: baseURL.path, isDirectory: &isDir), isDir.boolValue else {
                return .success("Tweaks directory is currently empty (no tweaks installed yet).")
            }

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

                let isEnabled = !rawName.hasSuffix(Self.disabledSuffix)
                let displayName = isEnabled ? rawName : String(rawName.dropLast(Self.disabledSuffix.count))
                let isFramework = childIsDir.boolValue && displayName.lowercased().hasSuffix(".framework")
                let isDylib = !childIsDir.boolValue && displayName.lowercased().hasSuffix(".dylib")
                let size = (try? lcCalculateItemSize(at: itemURL)) ?? 0

                if childIsDir.boolValue && !isFramework {
                    let subCount = ((try? fm.contentsOfDirectory(atPath: itemURL.path)) ?? [])
                        .filter { $0.lowercased() != "tweakinfo.plist" && $0 != ".DS_Store" }.count
                    let assigned = assignedAppsByFolder[displayName] ?? []
                    let assignedText = assigned.isEmpty ? "none" : assigned.joined(separator: ", ")
                    folders.append("- [FOLDER] \(displayName) | enabled=\(isEnabled) | items=\(subCount) | size=\(Self.formatBytes(size)) | assigned_apps=[\(assignedText)]")
                } else if isDylib || isFramework {
                    let kindTag = isFramework ? "FRAMEWORK" : "DYLIB"
                    let sigStatus = Self.signatureSummary(for: itemURL, isFramework: isFramework)
                    let protectedTag = displayName.lowercased() == "tweakloader.dylib" ? " [SYSTEM_LOADER]" : ""
                    items.append("- [\(kindTag)] \(displayName) | enabled=\(isEnabled) | size=\(Self.formatBytes(size)) | signed=\(sigStatus)\(protectedTag)")
                } else {
                    items.append("- [FILE] \(displayName) | enabled=\(isEnabled) | size=\(Self.formatBytes(size))")
                }
            }

            let header = folderArg.isEmpty
                ? "LiveContainer Tweaks (Global root: Tweaks/):"
                : "Tweak Folder 'Tweaks/\(baseURL.lastPathComponent)/' (assigned apps: \((assignedAppsByFolder[folderArg] ?? []).joined(separator: ", ").isEmpty ? "none" : (assignedAppsByFolder[folderArg] ?? []).joined(separator: ", "))):"

            var lines: [String] = [header]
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
        let allowed: Set<String> = ["create_folder", "assign_to_app", "enable", "disable", "sign_folder", "install_local", "delete"]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: create_folder, assign_to_app, enable, disable, sign_folder, install_local, delete.")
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
            if app.uiIsShared {
                return errorOutcome("Cannot assign a private tweak folder to shared app '\(app.displayName)'. Convert to private or manage in App Settings.")
            }

            if folderArg.isEmpty || folderArg.lowercased() == "none" {
                let prev = app.uiTweakFolder ?? "(none)"
                app.uiTweakFolder = nil
                app.appInfo.save()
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
            guard LCSharedUtils.certificatePassword() != nil else {
                return errorOutcome("Cannot sign tweaks: no JIT-less signing certificate is configured.")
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
            let isDeletingTopFolder = target.parentURL.standardizedFileURL.path == LCPath.tweakPath.standardizedFileURL.path
                && nameArg.isEmpty && !folderArg.isEmpty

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
        let allowed: Set<String> = ["list", "search", "updates", "refresh", "add", "remove"]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: list, search, updates, refresh, add, remove.")
        }

        let vm = AltStoreSourcesViewModel.shared
        vm.loadSourcesIfNeeded()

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
                return LCAgentToolExecutionOutcome(
                    content: "No apps matched '\(query)' across \(vm.sources.count) source(s). Try sources_manage(action: 'refresh') if sources haven't loaded yet."
                )
            }
            return LCAgentToolExecutionOutcome(
                content: LCAgentToolRegistry.truncateOutput("Source search results for '\(query)' (\(hits.count)):\n" + hits.joined(separator: "\n"))
            )

        case "updates":
            vm.recomputeAvailableUpdates()
            let updates = vm.availableUpdates
            if updates.isEmpty {
                return LCAgentToolExecutionOutcome(content: "All installed apps are up to date across \(vm.sources.count) configured source(s).")
            }
            var lines: [String] = ["Available app updates (\(updates.count)):"]
            for u in updates {
                lines.append("- \(u.installedApp.displayName) (\(u.sourceApp.bundleIdentifier)): \(u.currentDisplayVersion) -> \(u.latestDisplayVersion) | source=\(u.sourceName) | downloadURL=\(u.latestVersion.downloadURL.absoluteString)")
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))

        case "refresh":
            progressHandler?("Refreshing sources…", "\(vm.sources.count) source(s)")
            await vm.refreshAllSources()
            let loadedCount = vm.sources.filter { $0.source != nil }.count
            let failedCount = vm.sources.filter { $0.error != nil }.count
            return LCAgentToolExecutionOutcome(
                content: "Refreshed \(vm.sources.count) source(s): \(loadedCount) loaded, \(failedCount) failed, \(vm.availableUpdates.count) update(s) available."
            )

        case "add":
            let rawURL = trimmedArg(args, "url")
            guard !rawURL.isEmpty else {
                return errorOutcome("Missing required parameter 'url' for sources_manage(action: 'add').")
            }
            progressHandler?("Adding source…", rawURL)
            if let errorMessage = await vm.addSource(from: rawURL) {
                return errorOutcome("Failed to add source '\(rawURL)': \(errorMessage)")
            }
            if let added = vm.sources.last {
                let appCount = added.source?.apps.count ?? 0
                let errSuffix = added.error.map { " (fetch warning: \($0))" } ?? ""
                return LCAgentToolExecutionOutcome(
                    content: "Added source '\(added.displayName)' (\(added.url.absoluteString)) — \(appCount) app(s)\(errSuffix)."
                )
            }
            return LCAgentToolExecutionOutcome(content: "Added source '\(rawURL)'.")

        case "remove":
            let rawURL = trimmedArg(args, "url")
            guard !rawURL.isEmpty else {
                return errorOutcome("Missing required parameter 'url' for sources_manage(action: 'remove').")
            }
            guard let target = vm.sources.first(where: {
                $0.url.absoluteString.caseInsensitiveCompare(rawURL) == .orderedSame
                    || $0.displayName.caseInsensitiveCompare(rawURL) == .orderedSame
                    || $0.url.absoluteString.localizedCaseInsensitiveContains(rawURL)
            }) else {
                return errorOutcome("No configured source matched '\(rawURL)'. Call sources_manage(action: 'list') to see configured sources.")
            }
            let removedName = target.displayName
            let removedURL = target.url.absoluteString
            vm.removeSource(target)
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
            guard let url = validateHTTPURL(rawURL) else {
                return errorOutcome("Provide a valid http:// or https:// 'url' for download_ipa.")
            }
            let displayName = trimmedArg(args, "display_name")
            let bundleId = trimmedArg(args, "bundle_id")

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
            vm.loadSourcesIfNeeded()
            vm.recomputeAvailableUpdates()

            guard let candidate = vm.availableUpdates.first(where: { u in
                (!bundleId.isEmpty && (u.sourceApp.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame
                                       || u.installedApp.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame))
                    || (!displayName.isEmpty && u.installedApp.displayName.localizedCaseInsensitiveContains(displayName))
            }) else {
                return errorOutcome("No available source update found matching bundle_id='\(bundleId)' display_name='\(displayName)'. Call sources_manage(action: 'refresh') or sources_manage(action: 'updates').")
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
            vm.loadSourcesIfNeeded()
            vm.recomputeAvailableUpdates()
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
        let includeStorage = args["include_storage"]?.boolValue ?? true

        let model = DataManager.shared.model
        let versionInfo = LCUtils.getVersionInfo() ?? "unknown"
        let hostBundleId = Bundle.main.bundleIdentifier ?? "unknown"
        let storeName = LCUtils.getStoreName()
        let appScheme = LCUtils.appUrlScheme() ?? "unknown"
        let appGroupID = LCSharedUtils.appGroupID() ?? "(none)"
        let teamId = LCSharedUtils.teamIdentifier() ?? "(none)"
        let jitLessConfigured = LCSharedUtils.isJITLessConfigured()
        let hasCertPassword = LCSharedUtils.certificatePassword() != nil
        let txmRequired = LCUtils.isTXMScriptRequired()
        let multitaskModeRaw = LCUtils.appGroupUserDefault.integer(forKey: "LCMultitaskMode")
        let multitaskModeStr = (MultitaskMode(rawValue: multitaskModeRaw) ?? .virtualWindow) == .nativeWindow
            ? "nativeWindow"
            : "virtualWindow"
        let launchInMultitaskDefault = UserDefaults.standard.bool(forKey: "LCLaunchInMultitaskMode")
        let virtualCount = MultitaskDockManager.shared.apps.count
        let nativeCount = MultitaskWindowManager.appDict.count
        let activeDownloads = LCDownloadManager.shared.activeCount

        var lines: [String] = [
            "LiveContainer Diagnostics:",
            "- version: \(versionInfo)",
            "- host_bundle_id: \(hostBundleId) | scheme: \(appScheme) | instance: \(model.multiLCStatus == 2 ? "secondary" : "primary")",
            "- store: \(storeName) | team_id: \(teamId) | app_group: \(appGroupID)",
            "- signing_jitless: configured=\(jitLessConfigured), has_cert_password=\(hasCertPassword), txm_script_required=\(txmRequired)",
            "- multitask: mode=\(multitaskModeStr), default_launch_multitask=\(launchInMultitaskDefault), is_multitasking=\(MultitaskManager.isMultitasking()), virtual_windows=\(virtualCount), native_windows=\(nativeCount)",
            "- apps: visible=\(model.apps.count), hidden=\(model.hiddenApps.count) (unlocked=\(model.isHiddenAppUnlocked)), arm32_emulators=\(model.arm32EmuApps.count)",
            "- tweaks: folders=\(model.tweakFolderNames.count) | active_downloads=\(activeDownloads)",
            "- debug_studio: \(model.activeDebugApp.map { "\($0.displayName) (\($0.bundleIdentifier))" } ?? "closed")"
        ]

        if validateCert {
            progressHandler?("Running diagnostics…", "Validating signing certificate…")
            let (status, expDate, ou, certErr): (Int32, Date?, String?, String?) = await withCheckedContinuation { continuation in
                LCUtils.validateCertificate { status, date, orgUnit, error in
                    continuation.resume(returning: (status, date, orgUnit, error))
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
        let needsSecurityScope: Bool
    }

    @MainActor
    private static func resolveTargetDataContainer(args: [String: LCJSONValue]) -> ToolResolution<ResolvedDataContainer> {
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

        let containerURL = container.containerURL
        let needsScope = container.storageBookMark != nil
        let accessed = needsScope ? containerURL.startAccessingSecurityScopedResource() : false
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: containerURL.path, isDirectory: &isDir)
        if accessed { containerURL.stopAccessingSecurityScopedResource() }

        guard exists && isDir.boolValue else {
            return .failure(errorOutcome("Data container '\(container.name)' [\(container.folderName)] does not exist on disk yet."))
        }

        return .success(ResolvedDataContainer(
            appName: app.displayName,
            bundleId: app.bundleIdentifier,
            folderName: container.folderName,
            label: "data container '\(container.name)' [\(container.folderName)]",
            rootURL: containerURL,
            needsSecurityScope: needsScope
        ))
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
            changes.append("\(key): \(next) (unchanged)")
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
}
