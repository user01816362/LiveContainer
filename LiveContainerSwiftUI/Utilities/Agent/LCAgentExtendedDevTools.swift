//
//  LCAgentExtendedDevTools.swift
//  LiveContainerSwiftUI
//
//  Grouped extended developer tools for the on-device AI Agent:
//  - `studio_manage`: Studio project lifecycle, build settings, toolchain/SDK
//    management, builds with launch mode, diagnostics, and ZIP/GitHub import-export.
//  - `dumps_manage`: Binary dump header listing, cache pruning, retention,
//    ZIP export, and cancellation.
//  - `debug_inspect`: Deep Debug Studio inspection (network bodies, replay, HAR/log
//    export, UI events, rich FLEX UI hierarchy, live object/KVC inspection, heap
//    choose/snapshot/refs, NSNotificationCenter observers & leak detection, live
//    sandbox SQLite/FS explorer, dylibs, ObjC runtime, method tracing, memory
//    peek, runtime diagnostics, sandbox snapshot, Frida/LLDB info, overlays,
//    memory warning, clearing, network settings, Mac LAN, JIT, close).
//  - `debug_script`: 100% JIT-less JavaScriptCore live scripting inside the guest
//    app with ObjC, UI, Memory, Modules, Net, Notifications, DB, and Console APIs.
//

import Foundation

enum LCAgentExtendedDevTools {
    private static let maxOutputBytes = 24 * 1024
    private static let defaultNetworkBodyBytes = 16_384
    private static let maxNetworkBodyBytes = 24_576
    private static let sensitiveHeaderNames: Set<String> = [
        "authorization",
        "proxy-authorization",
        "cookie",
        "set-cookie",
        "x-api-key",
        "x-goog-api-key",
        "api-key",
        "x-auth-token",
        "x-amz-security-token"
    ]

    private enum Resolution<T: Sendable>: Sendable {
        case resolved(T)
        case failure(LCAgentToolExecutionOutcome)
    }

    // MARK: - Tool Definitions

    static var toolDefinitions: [LCAgentToolDefinition] {
        [
            studioManageDefinition,
            dumpsManageDefinition,
            debugInspectDefinition,
            debugScriptDefinition
        ]
    }

    private static var studioManageDefinition: LCAgentToolDefinition {
        LCAgentToolDefinition(
            name: "studio_manage",
            description: "Full LiveContainer Builder & Studio control: select/update/clone/delete projects, inspect/update per-project & global build/memory/live-diagnostics settings (non-secret; remote builder tokens are set in UI) or reset global builder prefs, inspect/list/download/pause/resume/cancel/import/resign/verify/delete the on-device LCToolchain.framework, fetch the optional Mac LAN builder companion script, open the Builder UI, test remote builder, build/install/launch apps (build_only, install_only, install_and_stage, install_and_multitask, install_and_debug_studio), build+install+relaunch module_dylibs in one turn, cancel builds, read diagnostics & raw build logs, export artifacts (auto/ipa/dylib/framework/deb/project_zip), ZIP/GitHub import-export, and inspect/clean build & module caches. For iOS SDK management use sdk_manage. Destructive actions require confirm=true.",
            inputSchema: schema(
                properties: [
                    "action": enumProp(
                        [
                            "select_project",
                            "update_project",
                            "clone_project",
                            "delete_project",
                            "export_zip",
                            "import_zip",
                            "import_github",
                            "get_settings",
                            "update_settings",
                            "reset_builder_prefs",
                            "toolchain_status",
                            "toolchain_list_releases",
                            "toolchain_download",
                            "toolchain_pause",
                            "toolchain_resume",
                            "toolchain_cancel",
                            "toolchain_import_local",
                            "toolchain_resign",
                            "toolchain_verify",
                            "toolchain_delete",
                            "remote_builder_script",
                            "open_builder",
                            "test_remote_builder",
                            "build",
                            "build_and_install_module",
                            "cancel_build",
                            "diagnostics",
                            "export_artifact",
                            "cache_manage"
                        ],
                        "Studio / Builder action to perform."
                    ),
                    "project_id": prop("string", "Studio project ID (defaults to active project, except select_project and delete_project)."),
                    "name": prop("string", "New display name for update_project."),
                    "bundle_identifier": prop("string", "New bundle identifier for update_project."),
                    "new_name": prop("string", "Display name for the cloned project (clone_project)."),
                    "new_bundle_identifier": prop("string", "Optional bundle identifier for the cloned project (clone_project)."),
                    "mode": enumProp(
                        [
                            "build_only",
                            "install_only",
                            "install_and_stage",
                            "install_and_multitask",
                            "install_and_debug_studio"
                        ],
                        "Launch mode for build (default build_only)."
                    ),
                    "configuration": enumProp(
                        ["debug", "release", "size"],
                        "Optional optimization override for build / build_and_install_module."
                    ),
                    "clean": prop("boolean", "Force a clean rebuild bypassing incremental .o cache (build / build_and_install_module; default false)."),
                    "max_compile_jobs": prop("integer", "Optional compile parallelism override (1-4 for build / build_and_install_module; 0-4 global max_parallel_jobs update in cache_manage)."),
                    "attach_debug": prop("boolean", "Attach LCDebugAgent when launching in stage/multitask/debug_studio (build) or relaunching target app (build_and_install_module)."),
                    "show_floating_overlay": prop("boolean", "Show floating AI Agent overlay when launching/relaunching (build / build_and_install_module)."),
                    "relaunch_mode": enumProp(
                        ["none", "stage", "multitask"],
                        "Optional post-install relaunch mode for target bundle_id in build_and_install_module (default 'none')."
                    ),
                    "bundle_id": prop("string", "Optional target installed app bundle ID to assign moduleFolder (and optionally relaunch) for build_and_install_module."),
                    "module_folder": prop("string", "Optional folder name inside Documents/Modules/ for build_and_install_module."),
                    "artifact": enumProp(
                        ["auto", "ipa", "dylib", "framework", "deb", "deb_rootful", "project_zip"],
                        "Artifact format for export_artifact (default 'auto')."
                    ),
                    "file_path": prop("string", "Optional relative file filter for diagnostics, or file to open in Editor for open_builder."),
                    "line": prop("integer", "Optional 1-based line number to jump to in Editor for open_builder."),
                    "tab": enumProp(
                        ["projects", "editor", "console", "sdks", "settings"],
                        "Builder hub tab to open for open_builder (default 'projects')."
                    ),
                    "severity": enumProp(
                        ["all", "error", "warning", "note"],
                        "Optional severity filter for diagnostics."
                    ),
                    "include_raw_log": prop("boolean", "Include paginated raw compiler/linker log lines in diagnostics (default false)."),
                    "log_offset": prop("integer", "0-based starting line offset for raw build log in diagnostics (default 0)."),
                    "log_limit": prop("integer", "Maximum raw build log lines to return in diagnostics (default 200, max 500)."),
                    "path": prop("string", "Local path inside Documents/, StudioProjects/, AppGroup/, Modules/, or tmp/ (import_zip, toolchain_import_local)."),
                    "custom_path": prop("string", "Optional custom LCToolchain.framework path for toolchain_status or toolchain_verify."),
                    "repo": prop("string", "Optional GitHub 'owner/repo' for toolchain_list_releases / toolchain_download (defaults to defaultReleaseRepo)."),
                    "url": prop("string", "Optional direct archive download URL for toolchain_download (auto-resolves latest release if omitted)."),
                    "release_tag": prop("string", "Optional release tag name for toolchain_download when 'url' is omitted."),
                    "sha256": prop("string", "Optional expected 64-character hex SHA-256 digest for toolchain_download."),
                    "repo_url": prop("string", "HTTPS github.com repository URL for import_github."),
                    "branch": prop("string", "Optional branch name for import_github."),
                    "cache_action": enumProp(
                        ["status", "clean"],
                        "Sub-action for cache_manage (default 'status')."
                    ),
                    "scope": enumProp(
                        ["project_build", "all_project_builds", "module_cache", "exports", "toolchain_temp", "all"],
                        "Cache scope for cache_manage(cache_action: 'clean')."
                    ),
                    "sdk_version": prop("string", "Optional iOS SDK version scope for cache_manage(cache_action: 'clean', scope: 'module_cache')."),
                    "memory_cap_mb": prop("integer", "Optional global memory cap in MB (0 = Auto, 0-4096) for cache_manage."),
                    "low_memory_mode": prop("boolean", "Optional global low-memory mode toggle for cache_manage."),
                    "confirm": prop("boolean", "Must be true for destructive actions: delete_project, toolchain_delete, and cache_manage(cache_action: 'clean')."),
                    "settings": .object([
                        "type": .string("object"),
                        "description": .string("Non-secret per-project LCStudioBuildSettings and/or global LCBuilderGlobalPreferences fields to update (update_settings)."),
                        "properties": .object([
                            "sdk_version": prop("string", "Target iOS SDK version (e.g. '27.2')."),
                            "minimum_ios_version": prop("string", "Minimum iOS deployment target (clamped to SDK)."),
                            "swift_language_version": enumProp(["5", "6"], "Swift language version."),
                            "strict_concurrency": enumProp(["minimal", "targeted", "complete"], "Strict concurrency level."),
                            "optimization_level": enumProp(["debug", "release", "size"], "Default optimization level."),
                            "target_type": enumProp(["app", "module_dylib", "framework", "swift_tests", "python", "web_app"], "Build target kind."),
                            "marketing_version": prop("string", "CFBundleShortVersionString (e.g. '1.0')."),
                            "build_number": prop("integer", "CFBundleVersion (1-99999)."),
                            "custom_compilation_conditions": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                                "description": .string("Replaces custom Swift #if flags.")
                            ]),
                            "extra_linker_flags": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                                "description": .string("Replaces extra linker flags.")
                            ]),
                            "linked_frameworks": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                                "description": .string("Replaces extra system/custom frameworks to link (e.g. ['AVFoundation', 'Metal']).")
                            ]),
                            "swift_flags": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                                "description": .string("Replaces extra swift-frontend flags.")
                            ]),
                            "c_flags": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                                "description": .string("Replaces extra Clang C/ObjC flags.")
                            ]),
                            "bridging_header": prop("string", "Relative path to Objective-C bridging header inside project ('' clears)."),
                            "info_plist_entries": .object([
                                "type": .string("object"),
                                "description": .string("Custom Info.plist key/value updates (set value to null to remove key).")
                            ]),
                            "entitlements": .object([
                                "type": .string("object"),
                                "description": .string("Custom entitlement key/value updates (set value to null to remove key).")
                            ]),
                            "max_compile_jobs": prop("integer", "Per-project max parallel compile jobs (0 = inherit global, 1-4)."),
                            "low_memory_mode": prop("boolean", "Per-project low-memory mode (disables -g & WMO to prevent Jetsam OOM)."),
                            "linux_container_id": prop("string", "Preferred Linux OS container ID for python/web_app targets ('' = auto)."),
                            "linux_entry_command": prop("string", "Custom Linux launch command for python/web_app targets ('' = auto)."),
                            "linux_dev_port": prop("integer", "Optional TCP dev server port (1-65535; 0 = auto) for python/web_app targets."),
                            "preferred_backend": enumProp(["auto", "on_device", "remote_builder", "custom"], "Preferred compiler backend."),
                            "remote_builder_url": prop("string", "Remote builder URL (https or LAN http; '' clears)."),
                            "remote_builder_auth_mode": enumProp(["none", "bearer", "xAPIKey", "customHeader"], "Remote builder auth mode."),
                            "remote_builder_auth_header_name": prop("string", "Custom auth header name when auth mode is customHeader."),
                            "usage_descriptions": .object([
                                "type": .string("array"),
                                "description": .string("Info.plist usage description updates (empty value removes key)."),
                                "items": .object([
                                    "type": .string("object"),
                                    "properties": .object([
                                        "key": prop("string", "Info.plist key (e.g. NSCameraUsageDescription)."),
                                        "value": prop("string", "Description text, or '' to remove.")
                                    ]),
                                    "required": .array([.string("key"), .string("value")])
                                ])
                            ]),
                            "memory_cap_mb": prop("integer", "Global Builder memory cap in MB (0 = Auto, 0-4096)."),
                            "max_parallel_jobs": prop("integer", "Global Builder max parallel compile jobs (0 = Auto, 1-4)."),
                            "global_low_memory_mode": prop("boolean", "Global Builder low-memory mode toggle."),
                            "auto_install_built_modules": prop("boolean", "Global: auto-install built module_dylib targets into Modules/."),
                            "default_module_folder": prop("string", "Global: default Modules/ subfolder for built modules ('' = global Modules/)."),
                            "auto_enable_built_modules": prop("boolean", "Global: auto-enable module loading for assigned app after build."),
                            "default_module_assign_bundle_id": prop("string", "Global: default target app bundle ID for built modules ('' = none)."),
                            "custom_toolchain_url": prop("string", "Global: custom remote builder URL or local toolchain path for backend='custom' ('' clears)."),
                            "live_lint_enabled": prop("boolean", "Global: Tier 1 real-time structural & static lint diagnostics."),
                            "live_typecheck_enabled": prop("boolean", "Global: Tier 2 background on-device Swift -typecheck & Clang -fsyntax-only diagnostics."),
                            "live_linux_lint_enabled": prop("boolean", "Global: Tier 3 background Linux OS CLI linters (tsc, eslint, ruff, shellcheck).")
                        ])
                    ])
                ],
                required: ["action"]
            )
        )
    }

    private static var dumpsManageDefinition: LCAgentToolDefinition {
        LCAgentToolDefinition(
            name: "dumps_manage",
            description: "Manage saved Binary Inspector dumps: list generated ObjC/Swift headers, prune prunable caches, enforce retention (keep_latest, delete_older_than), export ZIP, or cancel an active dump. Destructive actions require confirm=true.",
            inputSchema: schema(
                properties: [
                    "action": enumProp(
                        ["list_headers", "prune_caches", "keep_latest", "delete_older_than", "export_zip", "cancel"],
                        "Dump management action."
                    ),
                    "dump_id": prop("string", "Dump identifier (list_headers, export_zip)."),
                    "target_slug": prop("string", "Optional target binary slug for list_headers (defaults to first target)."),
                    "filter": prop("string", "Optional case-insensitive filter for list_headers."),
                    "limit": prop("integer", "Max headers returned (default 100, max 500)."),
                    "offset": prop("integer", "Pagination offset for list_headers (default 0)."),
                    "count": prop("integer", "Latest dumps to keep per bundle for keep_latest (>= 1, default 1)."),
                    "days": prop("integer", "Delete dumps older than this many days (>= 1) for delete_older_than."),
                    "bundle_id": prop("string", "Optional bundle ID scope for keep_latest or delete_older_than."),
                    "exclude_caches": prop("boolean", "Exclude prunable cache files in export_zip (default true)."),
                    "confirm": prop("boolean", "Must be true for prune_caches, keep_latest, and delete_older_than.")
                ],
                required: ["action"]
            )
        )
    }

    private static var debugInspectDefinition: LCAgentToolDefinition {
        LCAgentToolDefinition(
            name: "debug_inspect",
            description: "Inspect and control the active Debug Studio session: rich FLEX-style UI/UX hierarchy with obj_N handles/constraints/gestures/targets (ui_tree_rich), live object ivars/properties (object_inspect), safe read-only KVC (object_kvc), live heap search/snapshot/retainers (heap_choose/heap_snapshot/heap_refs), NSNotificationCenter observers & leak detector (notifications_observers), live sandbox SQLite/CoreData read-only queries (db_list/db_query), live sandbox file explorer (fs_list/fs_read), network bodies/replay/settings, HAR/log export, UI events, dylibs (with ASLR slide & UUID), ObjC runtime, JIT-less ObjC method tracing (trace_start/trace_stop/trace_read), safe read-only memory peek (mempeek), runtime diagnostics (runtime_diag), sandbox snapshot, Frida/LLDB info, overlays, memory warning, clear buffers (confirm=true), Mac LAN toggle, JIT attach, or close session. Outputs are secret-scrubbed and capped.",
            inputSchema: schema(
                properties: [
                    "action": enumProp(
                        [
                            "ui_tree_rich",
                            "object_inspect",
                            "object_kvc",
                            "heap_choose",
                            "heap_snapshot",
                            "heap_refs",
                            "notifications_observers",
                            "db_list",
                            "db_query",
                            "fs_list",
                            "fs_read",
                            "network_body",
                            "replay_network",
                            "export_har",
                            "export_logs",
                            "events",
                            "dylibs",
                            "objc_search",
                            "objc_inspect",
                            "trace_start",
                            "trace_stop",
                            "trace_read",
                            "mempeek",
                            "runtime_diag",
                            "sandbox",
                            "frida_info",
                            "toggle_xray",
                            "toggle_tap_inspect",
                            "toggle_notifications",
                            "memory_warning",
                            "clear",
                            "network_settings",
                            "set_mac_lan",
                            "attach_jit",
                            "close"
                        ],
                        "Debug Studio action."
                    ),
                    "max_depth": prop("integer", "Max view hierarchy traversal depth for ui_tree_rich (default 16, max 32)."),
                    "handle_or_addr": prop("string", "Live object handle (e.g. 'obj_12') or hex pointer address ('0x...') for object_inspect, object_kvc, or heap_refs."),
                    "key_path": prop("string", "Read-only Key-Value Coding path (e.g. 'view.frame', 'delegate') for object_kvc."),
                    "include_subclasses": prop("boolean", "Include subclasses when searching live heap instances with heap_choose (default true)."),
                    "app_only": prop("boolean", "Restrict to non-system app classes/observers for heap_snapshot or notifications_observers (default true)."),
                    "leaked_only": prop("boolean", "Only report likely leaked/dangling observers for notifications_observers (default false)."),
                    "sql": prop("string", "Read-only SQLite query (SELECT/PRAGMA/EXPLAIN) for db_query."),
                    "max_rows": prop("integer", "Max rows returned by db_query (default 100, max 500)."),
                    "relative_path": prop("string", "Sandbox-relative directory or file path for fs_list (default '') or fs_read."),
                    "request_id": prop("string", "Network transaction ID or unique prefix (network_body, replay_network)."),
                    "part": enumProp(["both", "request", "response"], "Payload part for network_body (default both)."),
                    "max_bytes": prop("integer", "Max UTF-8 output bytes for network_body (default 16384, max 24576) or fs_read (default 32768, max 65536)."),
                    "redact": prop("boolean", "Redact sensitive headers/bodies/cookies/keychain (network_body, export_har, runtime_diag; default true)."),
                    "level": enumProp(["all", "error", "warning", "info", "debug", "fault"], "Optional log level filter for export_logs."),
                    "kind": prop("string", "Optional UI event kind filter for events."),
                    "query": prop("string", "Search query (objc_search, events, trace_read)."),
                    "filter": prop("string", "Substring filter on dylib name/path (dylibs)."),
                    "include_system": prop("boolean", "Include system images in dylibs (default false unless filter is set)."),
                    "class_name": prop("string", "Objective-C class name for objc_inspect, heap_choose, trace_start, or trace_stop."),
                    "selector": prop("string", "Objective-C selector name (optionally prefixed with '-' or '+') for trace_start or trace_stop."),
                    "image": prop("string", "Image/dylib substring filter (objc_search; pass '@app' for non-system images) or target image name (mempeek)."),
                    "address": prop("string", "Absolute memory address in hex (0x...) or decimal for mempeek."),
                    "unslid_offset": prop("string", "Unslid virtual address or image-relative hex/decimal offset for mempeek when 'image' is set."),
                    "length": prop("integer", "Bytes to read for mempeek (1-4096, default 64)."),
                    "path": prop("string", "Database path for db_query, or optional substring/prefix filter on sandbox snapshot files."),
                    "section": enumProp(["all", "files", "defaults", "keychain", "cookies", "cache", "pasteboard", "bundle", "process"], "Snapshot section for sandbox or runtime_diag (default all)."),
                    "limit": prop("integer", "Max items returned (heap_choose/heap_refs: 50/200; heap_snapshot/notifications_observers: 100/500; events: 50/200; dylibs/objc_search: 100/500; trace_read: 50/250; sandbox/runtime_diag: 150/500)."),
                    "enabled": prop("boolean", "Target state (required for set_mac_lan; optional for toggle_*)."),
                    "target": enumProp(["logs", "network", "events", "all"], "Buffer to clear (clear)."),
                    "confirm": prop("boolean", "Must be true for clear."),
                    "network_settings": .object([
                        "type": .string("object"),
                        "description": .string("Optional capture settings to apply (omit to read current settings)."),
                        "properties": .object([
                            "paused": prop("boolean", "Pause network capture."),
                            "cache_media_bodies": prop("boolean", "Cache media response bodies."),
                            "cache_limit_mb": prop("integer", "Body cache limit in MB (>= 1)."),
                            "max_transactions": prop("integer", "Max buffered transactions (>= 10)."),
                            "redact_sensitive": prop("boolean", "Redact sensitive headers/bodies."),
                            "excluded_hosts": .object([
                                "type": .string("array"),
                                "items": .object(["type": .string("string")]),
                                "description": .string("Replaces excluded hosts list.")
                            ]),
                            "add_excluded_host": prop("string", "Add one excluded host."),
                            "remove_excluded_host": prop("string", "Remove one excluded host."),
                            "clear_excluded_hosts": prop("boolean", "Clear all excluded hosts when true.")
                        ])
                    ])
                ],
                required: ["action"]
            )
        )
    }

    private static var debugScriptDefinition: LCAgentToolDefinition {
        LCAgentToolDefinition(
            name: "debug_script",
            description: "Execute 100% JIT-less JavaScriptCore scripts inside the live guest app with access to ObjC (choose, inspect, trace, classes), UI, Memory, Modules, Net, Notifications, DB, and Console globals. Use 'eval' for one-shot evaluation (optionally persisting hooks), 'start' for a persistent script/hook session, 'list' to view active scripts and recent logs, and 'stop' to tear down one or all scripts.",
            inputSchema: schema(
                properties: [
                    "action": enumProp(
                        ["eval", "start", "list", "stop"],
                        "Script engine action: 'eval', 'start', 'list', or 'stop'."
                    ),
                    "source": prop("string", "JavaScript source code to evaluate or start inside the guest app (required for 'eval' and 'start')."),
                    "persist_hooks": prop("boolean", "When true during 'eval', keep any registered ObjC hooks/traces active after evaluation returns (default false)."),
                    "timeout_seconds": prop("number", "Execution timeout in seconds for 'eval' or 'start' (default 5, range 0.5-30)."),
                    "script_id": prop("string", "Identifier of a persistent script to stop (for 'stop' when stop_all is false)."),
                    "stop_all": prop("boolean", "When true during 'stop', stop all active persistent scripts and remove their hooks (default false).")
                ],
                required: ["action"]
            )
        )
    }

    // MARK: - Execution Dispatcher

    static func execute(
        toolCall: LCAgentToolCall,
        activeProjectId: String?,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome? {
        let args = toolCall.decodedArguments() ?? [:]

        switch toolCall.name {
        case "studio_manage":
            return await executeStudioManage(
                args: args,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            )
        case "dumps_manage":
            return await executeDumpsManage(args: args)
        case "debug_inspect":
            return await executeDebugInspect(args: args)
        case "debug_script":
            return await executeDebugScript(args: args)
        default:
            return nil
        }
    }

    // MARK: - 1. studio_manage

    @MainActor
    private static func executeStudioManage(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "select_project":
            return studioSelectProject(args: args)
        case "update_project":
            return studioUpdateProject(args: args, activeProjectId: activeProjectId)
        case "clone_project":
            return studioCloneProject(args: args, activeProjectId: activeProjectId)
        case "delete_project":
            return studioDeleteProject(args: args)
        case "get_settings":
            return studioGetSettings(args: args, activeProjectId: activeProjectId)
        case "update_settings":
            return studioUpdateSettings(args: args, activeProjectId: activeProjectId)
        case "reset_builder_prefs":
            return studioResetBuilderPrefs()
        case "toolchain_status":
            return studioToolchainStatus(args: args, activeProjectId: activeProjectId)
        case "toolchain_list_releases":
            return await studioToolchainListReleases(args: args)
        case "toolchain_download":
            return await studioToolchainDownload(args: args, progressHandler: progressHandler)
        case "toolchain_pause":
            return studioToolchainPause()
        case "toolchain_resume":
            return studioToolchainResume()
        case "toolchain_cancel":
            return studioToolchainCancel()
        case "toolchain_import_local":
            return await studioToolchainImportLocal(args: args, progressHandler: progressHandler)
        case "toolchain_resign":
            return await studioToolchainResign(progressHandler: progressHandler)
        case "toolchain_verify":
            return studioToolchainVerify(args: args)
        case "toolchain_delete":
            return studioToolchainDelete(args: args)
        case "remote_builder_script":
            return studioRemoteBuilderScript()
        case "open_builder":
            return studioOpenBuilder(args: args, activeProjectId: activeProjectId)
        case "test_remote_builder":
            return await studioTestRemoteBuilder(args: args, activeProjectId: activeProjectId)
        case "build", "build_with_mode":
            return await studioBuildWithMode(
                args: args,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            )
        case "build_and_install_module":
            return await studioBuildAndInstallModule(
                args: args,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            )
        case "cancel_build":
            return studioCancelBuild()
        case "diagnostics":
            return studioDiagnostics(args: args, activeProjectId: activeProjectId)
        case "export_artifact":
            return await studioExportArtifact(
                args: args,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            )
        case "cache_manage":
            return await studioCacheManage(args: args, activeProjectId: activeProjectId)
        case "export_zip":
            return await studioExportZip(args: args, activeProjectId: activeProjectId)
        case "import_zip":
            return await studioImportZip(args: args)
        case "import_github":
            return await studioImportGitHub(args: args)
        // Legacy sdk_* compatibility fallbacks delegated to sdk_manage (LCAgentSDKTools).
        case "sdk_list":
            var forwarded = args
            forwarded["action"] = .string("list")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        case "sdk_set_default":
            var forwarded = args
            forwarded["action"] = .string("set_default")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        case "sdk_import":
            var forwarded = args
            forwarded["action"] = .string("import_local")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        case "sdk_delete":
            var forwarded = args
            forwarded["action"] = .string("delete")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        case "sdk_clear_cache":
            var forwarded = args
            forwarded["action"] = .string("clear_cache")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        default:
            return errorOutcome("Unknown studio_manage action '\(action)'.")
        }
    }

    private static func resolveProjectId(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        allowActiveDefault: Bool
    ) -> Resolution<String> {
        let explicit = trimmedArg(args, "project_id")
        let candidate: String
        if !explicit.isEmpty {
            candidate = explicit
        } else if allowActiveDefault,
                  let active = activeProjectId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !active.isEmpty {
            candidate = active
        } else {
            let msg = allowActiveDefault
                ? "No active Studio project is selected. Pass 'project_id' or select/create a project first."
                : "Missing required parameter 'project_id'."
            return .failure(errorOutcome(msg))
        }

        guard isSafeSingleComponent(candidate) else {
            return .failure(errorOutcome("Invalid Studio project_id '\(candidate)'."))
        }
        return .resolved(candidate)
    }

    @MainActor
    private static func studioSelectProject(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: nil, allowActiveDefault: false) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            return errorOutcome("Studio project '\(projectId)' was not found.")
        }

        LCAgentSessionManager.shared.selectProject(id: project.id)
        DataManager.shared.model.builderRequestedProjectId = project.id
        let settings = LCStudioBuildManager.shared.loadSettings(for: project.id)
        return scrubbedCappedOutcome(
            """
            Selected Studio project '\(project.name)':
            - project_id: \(project.id)
            - bundle_identifier: \(project.bundleIdentifier)
            - target_type: \(settings.targetType.rawValue)
            - sdk_version: \(settings.sdkVersion) (min iOS \(settings.minimumIOSVersion))
            """
        )
    }

    @MainActor
    private static func studioUpdateProject(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        let newNameArg = trimmedArg(args, "name")
        let newBundleArg = trimmedArg(args, "bundle_identifier")
        guard !newNameArg.isEmpty || !newBundleArg.isEmpty else {
            return errorOutcome("Provide at least one of 'name' or 'bundle_identifier' for update_project.")
        }

        do {
            let updated = try LCStudioProjectStore.updateProjectMetadata(
                id: projectId,
                name: newNameArg.isEmpty ? nil : newNameArg,
                bundleIdentifier: newBundleArg.isEmpty ? nil : newBundleArg
            )
            LCAgentSessionManager.shared.reloadAll()
            return scrubbedCappedOutcome(
                """
                Updated Studio project metadata:
                - project_id: \(updated.id)
                - name: \(updated.name)
                - bundle_identifier: \(updated.bundleIdentifier)
                - sdk_version: \(updated.sdkVersion) (min iOS \(updated.minimumIOSVersion))
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioCloneProject(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        let newName = trimmedArg(args, "new_name").isEmpty ? trimmedArg(args, "name") : trimmedArg(args, "new_name")
        guard !newName.isEmpty else {
            return errorOutcome("Missing required parameter 'new_name' for clone_project.")
        }
        let newBundle = trimmedArg(args, "new_bundle_identifier")

        do {
            let cloned = try LCStudioProjectStore.cloneProject(
                id: projectId,
                newName: newName,
                newBundleIdentifier: newBundle.isEmpty ? nil : newBundle
            )
            LCAgentSessionManager.shared.reloadAll()
            let fileCount = LCStudioProjectStore.listRelativeFiles(projectId: cloned.id).count
            return scrubbedCappedOutcome(
                """
                Cloned Studio project '\(projectId)' -> '\(cloned.name)':
                - new_project_id: \(cloned.id)
                - bundle_identifier: \(cloned.bundleIdentifier)
                - sdk_version: \(cloned.sdkVersion) (min iOS \(cloned.minimumIOSVersion))
                - files: \(fileCount)
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioDeleteProject(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("delete_project")
        }
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: nil, allowActiveDefault: false) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        if LCStudioBuildManager.shared.isBuilding {
            return errorOutcome("Cannot delete a Studio project while a build is in progress. Call cancel_build first.")
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            return errorOutcome("Studio project '\(projectId)' was not found.")
        }

        do {
            try LCAgentSessionManager.shared.deleteProject(id: projectId)
            LCAgentKeychain.deleteRemoteBuilderToken(for: projectId)
            return LCAgentToolExecutionOutcome(
                content: "Deleted Studio project '\(project.name)' (id=\(project.id), bundle_id=\(project.bundleIdentifier))."
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioGetSettings(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            return errorOutcome("Studio project '\(projectId)' was not found.")
        }

        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()
        var settings = LCStudioBuildManager.shared.loadSettings(for: projectId)
        // Never retain or inspect plaintext remoteBuilderToken.
        settings.remoteBuilderToken = ""

        let prefs = LCBuilderGlobalPreferences.shared
        let availMem = LCBuilderGlobalPreferences.availableMemoryBytes()
        let footprint = LCBuilderGlobalPreferences.currentFootprintBytes()
        let physMem = ProcessInfo.processInfo.physicalMemory

        let hasToken = LCAgentKeychain.hasRemoteBuilderToken(for: projectId)
        let isSDKInstalled = sdkManager.installedSDKs.contains { $0.version == settings.sdkVersion }
        let validTargets = sdkManager.validDeploymentTargets(for: settings.sdkVersion)
        let trimmedURL = settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let scrubbedURL = trimmedURL.isEmpty
            ? "(not configured)"
            : LCAgentKeychain.scrubSecrets(from: trimmedURL)
        let customToolchain = prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let scrubbedCustomToolchain = customToolchain.isEmpty
            ? "(not configured)"
            : LCAgentKeychain.scrubSecrets(from: customToolchain)

        var lines: [String] = [
            "Builder → Settings → Toolchain: \(project.name) (\(project.id))",
            "- bundle_identifier: \(project.bundleIdentifier)",
            "- target_type: \(settings.targetType.rawValue)",
            "- marketing_version: \(settings.marketingVersion)",
            "- build_number: \(settings.buildNumber)",
            "- sdk_version: \(settings.sdkVersion) (installed=\(isSDKInstalled))",
            "- minimum_ios_version: \(settings.minimumIOSVersion) (valid: \(validTargets.joined(separator: ", ")))",
            "- swift_language_version: \(settings.swiftLanguageVersion)",
            "- strict_concurrency: \(settings.strictConcurrency)",
            "- optimization_level: \(settings.optimizationLevel)",
            "- custom_compilation_conditions: \(settings.customCompilationConditions.isEmpty ? "[]" : settings.customCompilationConditions.joined(separator: ", "))",
            "- extra_linker_flags: \(settings.extraLinkerFlags.isEmpty ? "[]" : settings.extraLinkerFlags.joined(separator: " "))",
            "- linked_frameworks: \(settings.linkedFrameworks.isEmpty ? "[]" : settings.linkedFrameworks.joined(separator: ", "))",
            "- swift_flags: \(settings.swiftFlags.isEmpty ? "[]" : settings.swiftFlags.joined(separator: " "))",
            "- c_flags: \(settings.cFlags.isEmpty ? "[]" : settings.cFlags.joined(separator: " "))",
            "- bridging_header: \((settings.bridgingHeaderPath?.isEmpty == false) ? settings.bridgingHeaderPath! : "(none)")",
            "- max_compile_jobs: \(settings.maxCompileJobs == 0 ? "0 (inherit global)" : "\(settings.maxCompileJobs)")",
            "- low_memory_mode: \(settings.lowMemoryMode)",
            "- preferred_backend: \(settings.preferredBackend.rawValue)",
            "- remote_builder_url: \(scrubbedURL)",
            "- remote_builder_auth_mode: \(settings.remoteBuilderAuthMode.rawValue)",
            "- remote_builder_auth_header_name: \(settings.remoteBuilderAuthHeaderName)",
            "- has_remote_builder_token: \(hasToken)"
        ]

        if settings.usageDescriptions.isEmpty {
            lines.append("- usage_descriptions: {}")
        } else {
            lines.append("- usage_descriptions (\(settings.usageDescriptions.count)):")
            for key in settings.usageDescriptions.keys.sorted() {
                lines.append("  - \(key): \(settings.usageDescriptions[key] ?? "")")
            }
        }

        if settings.infoPlistEntries.isEmpty {
            lines.append("- info_plist_entries: {}")
        } else {
            lines.append("- info_plist_entries (\(settings.infoPlistEntries.count)):")
            for key in settings.infoPlistEntries.keys.sorted() {
                let valStr = settings.infoPlistEntries[key].map(formatJSONValueCompact) ?? ""
                lines.append("  - \(key): \(valStr)")
            }
        }

        if settings.entitlements.isEmpty {
            lines.append("- entitlements: {}")
        } else {
            lines.append("- entitlements (\(settings.entitlements.count)):")
            for key in settings.entitlements.keys.sorted() {
                let valStr = settings.entitlements[key].map(formatJSONValueCompact) ?? ""
                lines.append("  - \(key): \(valStr)")
            }
        }

        lines.append("")
        lines.append("Global Builder Preferences & Memory Telemetry:")
        lines.append("- memory_cap_mb: \(prefs.memoryCapMB == 0 ? "0 (Auto)" : "\(prefs.memoryCapMB) MB")")
        lines.append("- max_parallel_jobs: \(prefs.maxParallelJobs == 0 ? "0 (Auto)" : "\(prefs.maxParallelJobs)") (effective_jobs=\(prefs.effectiveCompileJobs))")
        lines.append("- global_low_memory_mode: \(prefs.lowMemoryMode)")
        lines.append("- auto_install_built_modules: \(prefs.autoInstallBuiltModules)")
        lines.append("- default_module_folder: \(prefs.defaultModuleFolder.isEmpty ? "(global Modules/)" : prefs.defaultModuleFolder)")
        lines.append("- auto_enable_built_modules: \(prefs.autoEnableBuiltModules)")
        lines.append("- default_module_assign_bundle_id: \(prefs.defaultModuleAssignBundleID.isEmpty ? "(none)" : prefs.defaultModuleAssignBundleID)")
        lines.append("- custom_toolchain_url: \(scrubbedCustomToolchain)")
        lines.append("- live_lint_enabled: \(prefs.liveLintEnabled)")
        lines.append("- live_typecheck_enabled: \(prefs.liveTypecheckEnabled)")
        lines.append("- live_linux_lint_enabled: \(prefs.liveLinuxLintEnabled)")
        lines.append("- os_proc_available_memory: \(formatMemoryMB(availMem)) (\(availMem) bytes)")
        lines.append("- phys_footprint: \(formatMemoryMB(footprint)) (\(footprint) bytes)")
        lines.append("- physical_memory: \(formatMemoryMB(physMem))")

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func studioUpdateSettings(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        guard let patch = args["settings"]?.objectValue, !patch.isEmpty else {
            return errorOutcome("Missing or empty required object parameter 'settings'.")
        }

        let globalKeys: Set<String> = [
            "memory_cap_mb",
            "max_parallel_jobs",
            "global_low_memory_mode",
            "auto_install_built_modules",
            "default_module_folder",
            "auto_enable_built_modules",
            "default_module_assign_bundle_id",
            "custom_toolchain_url",
            "live_lint_enabled",
            "live_typecheck_enabled",
            "live_linux_lint_enabled"
        ]
        let hasProjectKeys = patch.keys.contains { !globalKeys.contains($0) }

        var resolvedProject: LCStudioProjectInfo? = nil
        if hasProjectKeys {
            switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
            case .resolved(let id):
                guard let project = LCStudioProjectStore.loadProject(id: id) else {
                    return errorOutcome("Studio project '\(id)' was not found.")
                }
                resolvedProject = project
            case .failure(let err):
                return err
            }
        } else if case .resolved(let id) = resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
            resolvedProject = LCStudioProjectStore.loadProject(id: id)
        }

        let buildManager = LCStudioBuildManager.shared
        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()
        let prefs = LCBuilderGlobalPreferences.shared

        var settings = resolvedProject.map { buildManager.loadSettings(for: $0.id) } ?? LCStudioBuildSettings()
        settings.remoteBuilderToken = ""

        var changes: [String] = []
        var globalUpdates: [() -> Void] = []
        var notes: [String] = []
        var errors: [String] = []

        for key in patch.keys.sorted() {
            let value = patch[key]!
            switch key {
            case "sdk_version":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty else {
                    errors.append("sdk_version: expected non-empty string.")
                    continue
                }
                let before = settings.sdkVersion
                settings.sdkVersion = raw
                changes.append("sdk_version: \(before) -> \(raw)")

            case "minimum_ios_version":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty else {
                    errors.append("minimum_ios_version: expected non-empty string.")
                    continue
                }
                let before = settings.minimumIOSVersion
                settings.minimumIOSVersion = raw
                changes.append("minimum_ios_version: \(before) -> \(raw)")

            case "swift_language_version":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      raw == "5" || raw == "6" else {
                    errors.append("swift_language_version: expected '5' or '6'.")
                    continue
                }
                let before = settings.swiftLanguageVersion
                settings.swiftLanguageVersion = raw
                changes.append("swift_language_version: \(before) -> \(raw)")

            case "strict_concurrency":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      raw == "minimal" || raw == "targeted" || raw == "complete" else {
                    errors.append("strict_concurrency: expected 'minimal', 'targeted', or 'complete'.")
                    continue
                }
                let before = settings.strictConcurrency
                settings.strictConcurrency = raw
                changes.append("strict_concurrency: \(before) -> \(raw)")

            case "optimization_level":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      let parsed = LCStudioOptimizationLevel(rawValue: raw) else {
                    errors.append("optimization_level: expected 'debug', 'release', or 'size'.")
                    continue
                }
                let before = settings.optimizationLevel
                settings.optimizationLevel = parsed.rawValue
                changes.append("optimization_level: \(before) -> \(parsed.rawValue)")

            case "target_type":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      let parsed = LCStudioTargetType(rawValue: raw) else {
                    errors.append("target_type: expected 'app', 'module_dylib', 'framework', 'swift_tests', 'python', or 'web_app'.")
                    continue
                }
                let before = settings.targetType.rawValue
                settings.targetType = parsed
                changes.append("target_type: \(before) -> \(parsed.rawValue)")

            case "marketing_version":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty else {
                    errors.append("marketing_version: expected non-empty string.")
                    continue
                }
                let before = settings.marketingVersion
                settings.marketingVersion = raw
                changes.append("marketing_version: \(before) -> \(raw)")

            case "build_number":
                guard let raw = value.intValue else {
                    errors.append("build_number: expected integer.")
                    continue
                }
                let clamped = min(max(1, raw), 99_999)
                let before = settings.buildNumber
                settings.buildNumber = clamped
                let suffix = clamped != raw ? " (clamped from \(raw))" : ""
                changes.append("build_number: \(before) -> \(clamped)\(suffix)")

            case "custom_compilation_conditions":
                guard let arr = value.arrayValue else {
                    errors.append("custom_compilation_conditions: expected array of strings.")
                    continue
                }
                var parsed: [String] = []
                var seen = Set<String>()
                for item in arr {
                    guard let rawToken = item.stringValue else {
                        errors.append("custom_compilation_conditions: all items must be strings.")
                        break
                    }
                    var token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !token.isEmpty else { continue }
                    if token.hasPrefix("-D") && token.count > 2 {
                        token = String(token.dropFirst(2))
                    }
                    if seen.insert(token).inserted {
                        parsed.append(token)
                    }
                }
                settings.customCompilationConditions = parsed
                changes.append("custom_compilation_conditions: [\(parsed.joined(separator: ", "))]")

            case "extra_linker_flags":
                guard let arr = value.arrayValue else {
                    errors.append("extra_linker_flags: expected array of strings.")
                    continue
                }
                var parsed: [String] = []
                for item in arr {
                    guard let rawFlag = item.stringValue else {
                        errors.append("extra_linker_flags: all items must be strings.")
                        break
                    }
                    let flag = rawFlag.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !flag.isEmpty {
                        parsed.append(flag)
                    }
                }
                settings.extraLinkerFlags = parsed
                changes.append("extra_linker_flags: [\(parsed.joined(separator: " "))]")

            case "linked_frameworks":
                guard let arr = value.arrayValue else {
                    errors.append("linked_frameworks: expected array of framework name strings.")
                    continue
                }
                var parsed: [String] = []
                var seen = Set<String>()
                for item in arr {
                    guard let rawFw = item.stringValue else {
                        errors.append("linked_frameworks: all items must be strings.")
                        break
                    }
                    var fw = rawFw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if fw.hasSuffix(".framework") {
                        fw = String(fw.dropLast(".framework".count))
                    }
                    guard !fw.isEmpty else { continue }
                    if seen.insert(fw).inserted {
                        parsed.append(fw)
                    }
                }
                settings.linkedFrameworks = parsed
                changes.append("linked_frameworks: [\(parsed.joined(separator: ", "))]")

            case "swift_flags":
                guard let arr = value.arrayValue else {
                    errors.append("swift_flags: expected array of strings.")
                    continue
                }
                var parsed: [String] = []
                for item in arr {
                    guard let rawFlag = item.stringValue else {
                        errors.append("swift_flags: all items must be strings.")
                        break
                    }
                    let flag = rawFlag.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !flag.isEmpty { parsed.append(flag) }
                }
                settings.swiftFlags = parsed
                changes.append("swift_flags: [\(parsed.joined(separator: " "))]")

            case "c_flags":
                guard let arr = value.arrayValue else {
                    errors.append("c_flags: expected array of strings.")
                    continue
                }
                var parsed: [String] = []
                for item in arr {
                    guard let rawFlag = item.stringValue else {
                        errors.append("c_flags: all items must be strings.")
                        break
                    }
                    let flag = rawFlag.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !flag.isEmpty { parsed.append(flag) }
                }
                settings.cFlags = parsed
                changes.append("c_flags: [\(parsed.joined(separator: " "))]")

            case "bridging_header":
                guard let raw = value.stringValue else {
                    errors.append("bridging_header: expected string ('' clears).")
                    continue
                }
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.isEmpty {
                    settings.bridgingHeaderPath = nil
                    changes.append("bridging_header: cleared")
                } else {
                    if let project = resolvedProject {
                        do {
                            _ = try LCStudioProjectStore.resolveSafePath(projectId: project.id, relativePath: cleaned)
                        } catch {
                            errors.append("bridging_header: \(error.localizedDescription)")
                            continue
                        }
                    }
                    settings.bridgingHeaderPath = cleaned
                    changes.append("bridging_header: \(cleaned)")
                }

            case "info_plist_entries":
                guard let dict = value.objectValue else {
                    errors.append("info_plist_entries: expected object of key/value pairs (null removes key).")
                    continue
                }
                var updatedCount = 0
                for (entryKey, entryVal) in dict {
                    let cleanKey = entryKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanKey.isEmpty else { continue }
                    if case .null = entryVal {
                        settings.infoPlistEntries.removeValue(forKey: cleanKey)
                    } else {
                        settings.infoPlistEntries[cleanKey] = entryVal
                    }
                    updatedCount += 1
                }
                changes.append("info_plist_entries: applied \(updatedCount) entry update(s) (total=\(settings.infoPlistEntries.count))")

            case "entitlements":
                guard let dict = value.objectValue else {
                    errors.append("entitlements: expected object of key/value pairs (null removes key).")
                    continue
                }
                var updatedCount = 0
                for (entKey, entVal) in dict {
                    let cleanKey = entKey.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanKey.isEmpty else { continue }
                    if case .null = entVal {
                        settings.entitlements.removeValue(forKey: cleanKey)
                    } else {
                        settings.entitlements[cleanKey] = entVal
                    }
                    updatedCount += 1
                }
                changes.append("entitlements: applied \(updatedCount) entry update(s) (total=\(settings.entitlements.count))")

            case "max_compile_jobs":
                guard let raw = value.intValue else {
                    errors.append("max_compile_jobs: expected integer (0-4).")
                    continue
                }
                let clamped = max(0, min(raw, 4))
                let before = settings.maxCompileJobs
                settings.maxCompileJobs = clamped
                changes.append("max_compile_jobs: \(before) -> \(clamped)")

            case "low_memory_mode":
                guard let flag = value.boolValue else {
                    errors.append("low_memory_mode: expected boolean.")
                    continue
                }
                let before = settings.lowMemoryMode
                settings.lowMemoryMode = flag
                changes.append("low_memory_mode: \(before) -> \(flag)")

            case "linux_container_id":
                guard let raw = value.stringValue else {
                    errors.append("linux_container_id: expected string ('' = auto).")
                    continue
                }
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.linuxContainerId = cleaned.isEmpty ? nil : cleaned
                changes.append("linux_container_id: \(cleaned.isEmpty ? "auto" : cleaned)")

            case "linux_entry_command":
                guard let raw = value.stringValue else {
                    errors.append("linux_entry_command: expected string ('' = auto).")
                    continue
                }
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                settings.linuxEntryCommand = cleaned.isEmpty ? nil : cleaned
                changes.append("linux_entry_command: \(cleaned.isEmpty ? "auto" : cleaned)")

            case "linux_dev_port":
                guard let raw = value.intValue else {
                    errors.append("linux_dev_port: expected integer (0 = auto, or 1-65535).")
                    continue
                }
                if raw == 0 {
                    settings.linuxDevPort = nil
                    changes.append("linux_dev_port: auto")
                } else if (1...65535).contains(raw) {
                    settings.linuxDevPort = raw
                    changes.append("linux_dev_port: \(raw)")
                } else {
                    errors.append("linux_dev_port: must be 0 (auto) or 1-65535.")
                }

            case "preferred_backend":
                guard let raw = value.stringValue,
                      let parsed = parseToolchainBackendKind(raw) else {
                    errors.append("preferred_backend: expected 'auto', 'on_device', 'remote_builder', or 'custom'.")
                    continue
                }
                let before = settings.preferredBackend.rawValue
                settings.preferredBackend = parsed
                changes.append("preferred_backend: \(before) -> \(parsed.rawValue)")

            case "remote_builder_url":
                guard let raw = value.stringValue else {
                    errors.append("remote_builder_url: expected string.")
                    continue
                }
                let cleaned = raw
                    .replacingOccurrences(of: "\r", with: "")
                    .replacingOccurrences(of: "\n", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.isEmpty {
                    settings.remoteBuilderURL = ""
                    changes.append("remote_builder_url: cleared")
                } else {
                    do {
                        let validated = try LCAgentEndpointValidator.validate(cleaned)
                        settings.remoteBuilderURL = validated.absoluteString
                        changes.append("remote_builder_url: \(LCAgentKeychain.scrubSecrets(from: validated.absoluteString))")
                    } catch {
                        errors.append("remote_builder_url: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
                    }
                }

            case "remote_builder_auth_mode":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      let parsed = parseRemoteBuilderAuthMode(raw) else {
                    errors.append("remote_builder_auth_mode: expected 'none', 'bearer', 'xAPIKey', or 'customHeader'.")
                    continue
                }
                let before = settings.remoteBuilderAuthMode.rawValue
                settings.remoteBuilderAuthMode = parsed
                changes.append("remote_builder_auth_mode: \(before) -> \(parsed.rawValue)")

            case "remote_builder_auth_header_name":
                guard let raw = value.stringValue else {
                    errors.append("remote_builder_auth_header_name: expected string.")
                    continue
                }
                let sanitized = LCAgentKeychain.sanitizeHeaderName(raw, fallback: "X-API-Key")
                let before = settings.remoteBuilderAuthHeaderName
                settings.remoteBuilderAuthHeaderName = sanitized
                changes.append("remote_builder_auth_header_name: \(before) -> \(sanitized)")

            case "usage_descriptions":
                guard let arr = value.arrayValue else {
                    errors.append("usage_descriptions: expected array of {key, value} objects.")
                    continue
                }
                var updatedCount = 0
                for item in arr {
                    guard let obj = item.objectValue,
                          let descKey = obj["key"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !descKey.isEmpty,
                          let descVal = obj["value"]?.stringValue else {
                        errors.append("usage_descriptions: each item requires non-empty string 'key' and string 'value'.")
                        continue
                    }
                    let trimmedVal = descVal.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmedVal.isEmpty {
                        settings.usageDescriptions.removeValue(forKey: descKey)
                    } else {
                        settings.usageDescriptions[descKey] = trimmedVal
                    }
                    updatedCount += 1
                }
                changes.append("usage_descriptions: applied \(updatedCount) entry update(s) (total=\(settings.usageDescriptions.count))")

            // Global LCBuilderGlobalPreferences fields
            case "memory_cap_mb":
                guard let raw = value.intValue else {
                    errors.append("memory_cap_mb: expected integer (0-4096).")
                    continue
                }
                let clamped = max(0, min(raw, 4096))
                let before = prefs.memoryCapMB
                globalUpdates.append { prefs.memoryCapMB = clamped }
                changes.append("global.memory_cap_mb: \(before) -> \(clamped)")

            case "max_parallel_jobs":
                guard let raw = value.intValue else {
                    errors.append("max_parallel_jobs: expected integer (0-4).")
                    continue
                }
                let clamped = max(0, min(raw, 4))
                let before = prefs.maxParallelJobs
                globalUpdates.append { prefs.maxParallelJobs = clamped }
                changes.append("global.max_parallel_jobs: \(before) -> \(clamped)")

            case "global_low_memory_mode":
                guard let flag = value.boolValue else {
                    errors.append("global_low_memory_mode: expected boolean.")
                    continue
                }
                let before = prefs.lowMemoryMode
                globalUpdates.append { prefs.lowMemoryMode = flag }
                changes.append("global.low_memory_mode: \(before) -> \(flag)")

            case "auto_install_built_modules":
                guard let flag = value.boolValue else {
                    errors.append("auto_install_built_modules: expected boolean.")
                    continue
                }
                let before = prefs.autoInstallBuiltModules
                globalUpdates.append { prefs.autoInstallBuiltModules = flag }
                changes.append("global.auto_install_built_modules: \(before) -> \(flag)")

            case "default_module_folder":
                guard let raw = value.stringValue else {
                    errors.append("default_module_folder: expected string ('' for global Modules/).")
                    continue
                }
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty && !isSafeSingleComponent(cleaned) {
                    errors.append("default_module_folder: invalid folder name '\(cleaned)'.")
                    continue
                }
                let before = prefs.defaultModuleFolder
                globalUpdates.append { prefs.defaultModuleFolder = cleaned }
                changes.append("global.default_module_folder: '\(before)' -> '\(cleaned)'")

            case "auto_enable_built_modules":
                guard let flag = value.boolValue else {
                    errors.append("auto_enable_built_modules: expected boolean.")
                    continue
                }
                let before = prefs.autoEnableBuiltModules
                globalUpdates.append { prefs.autoEnableBuiltModules = flag }
                changes.append("global.auto_enable_built_modules: \(before) -> \(flag)")

            case "default_module_assign_bundle_id":
                guard let raw = value.stringValue else {
                    errors.append("default_module_assign_bundle_id: expected string ('' clears).")
                    continue
                }
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                let before = prefs.defaultModuleAssignBundleID
                globalUpdates.append { prefs.defaultModuleAssignBundleID = cleaned }
                changes.append("global.default_module_assign_bundle_id: '\(before)' -> '\(cleaned)'")

            case "custom_toolchain_url":
                guard let raw = value.stringValue else {
                    errors.append("custom_toolchain_url: expected string ('' clears).")
                    continue
                }
                let cleaned = raw
                    .replacingOccurrences(of: "\r", with: "")
                    .replacingOccurrences(of: "\n", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.isEmpty {
                    globalUpdates.append { prefs.customToolchainURL = "" }
                    changes.append("global.custom_toolchain_url: cleared")
                } else if cleaned.hasPrefix("/") {
                    globalUpdates.append { prefs.customToolchainURL = cleaned }
                    changes.append("global.custom_toolchain_url: \(cleaned)")
                } else {
                    do {
                        let validated = try LCAgentEndpointValidator.validate(cleaned)
                        globalUpdates.append { prefs.customToolchainURL = validated.absoluteString }
                        changes.append("global.custom_toolchain_url: \(LCAgentKeychain.scrubSecrets(from: validated.absoluteString))")
                    } catch {
                        errors.append("custom_toolchain_url: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
                    }
                }

            case "live_lint_enabled":
                guard let flag = value.boolValue else {
                    errors.append("live_lint_enabled: expected boolean.")
                    continue
                }
                let before = prefs.liveLintEnabled
                globalUpdates.append { prefs.liveLintEnabled = flag }
                changes.append("global.live_lint_enabled: \(before) -> \(flag)")

            case "live_typecheck_enabled":
                guard let flag = value.boolValue else {
                    errors.append("live_typecheck_enabled: expected boolean.")
                    continue
                }
                let before = prefs.liveTypecheckEnabled
                globalUpdates.append { prefs.liveTypecheckEnabled = flag }
                changes.append("global.live_typecheck_enabled: \(before) -> \(flag)")

            case "live_linux_lint_enabled":
                guard let flag = value.boolValue else {
                    errors.append("live_linux_lint_enabled: expected boolean.")
                    continue
                }
                let before = prefs.liveLinuxLintEnabled
                globalUpdates.append { prefs.liveLinuxLintEnabled = flag }
                changes.append("global.live_linux_lint_enabled: \(before) -> \(flag)")

            case "remote_builder_token":
                errors.append("remote_builder_token: remote builder tokens must be entered directly in Builder → Settings → Toolchain UI (Keychain).")

            default:
                errors.append("\(key): unknown setting key.")
            }
        }

        guard errors.isEmpty else {
            return errorOutcome("Refused to save Studio settings due to validation error(s):\n- " + errors.joined(separator: "\n- "))
        }

        for update in globalUpdates {
            update()
        }

        if hasProjectKeys, let project = resolvedProject {
            // Clamp minimumIOSVersion cleanly if it exceeds sdkVersion (or valid SDK target range).
            let clampedMinOS = clampMinimumIOSVersion(
                settings.minimumIOSVersion,
                forSDK: settings.sdkVersion,
                sdkManager: sdkManager
            )
            if clampedMinOS != settings.minimumIOSVersion {
                notes.append("Clamped minimum_ios_version from \(settings.minimumIOSVersion) to \(clampedMinOS) for SDK \(settings.sdkVersion).")
                settings.minimumIOSVersion = clampedMinOS
            }

            settings.remoteBuilderToken = ""
            buildManager.saveSettings(settings, for: project.id, remoteToken: nil)
        }

        let header = resolvedProject.map { "Updated Builder settings for '\($0.name)' (\($0.id)):" }
            ?? "Updated global Builder preferences:"
        var lines: [String] = [header]
        lines.append(contentsOf: changes.map { "- \($0)" })
        for note in notes {
            lines.append("- note: \(note)")
        }
        if let project = resolvedProject {
            lines.append("- has_remote_builder_token: \(LCAgentKeychain.hasRemoteBuilderToken(for: project.id))")
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func studioToolchainStatus(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let buildManager = LCStudioBuildManager.shared
        let sdkManager = LCSDKManager.shared
        let prefs = LCBuilderGlobalPreferences.shared
        let toolchainManager = LCToolchainManager.shared
        buildManager.refreshToolchainAvailability()
        sdkManager.reloadSDKs()

        let customPath = resolveCustomToolchainPath(args: args, prefs: prefs)
        let inspection = toolchainManager.refreshInspection(customPath: customPath)
        let avail = LCStudioToolchainAvailability.detect()
        let availMem = LCBuilderGlobalPreferences.availableMemoryBytes()
        let footprint = LCBuilderGlobalPreferences.currentFootprintBytes()
        let physMem = ProcessInfo.processInfo.physicalMemory

        var lines: [String] = [
            "Builder Toolchain & Memory Status:",
            "- on_device_ready: \(inspection.isReadyForOnDeviceBuild)",
            "- on_device_available: \(avail.onDeviceFrameworkPresent)",
            "- location: \(inspection.location.rawValue)",
            "- signature_state: \(inspection.signatureState.rawValue)",
            "- has_p12_signing_cert: \(toolchainManager.hasP12SigningCertificate())",
            "- summary: \(inspection.summary)",
            "- availability_description: \(avail.description)"
        ]
        if let fwPath = inspection.frameworkPath {
            lines.append("- framework_path: \(fwPath)")
        }
        if let binPath = inspection.binaryPath ?? avail.onDevicePath {
            lines.append("- binary_path: \(binPath)")
        }
        if let swiftTag = inspection.swiftTag {
            lines.append("- swift_tag: \(swiftTag)")
        }
        if let sdkBuilt = inspection.builtWithSDKVersion {
            lines.append("- built_with_sdk_version: \(sdkBuilt)")
        }
        lines.append("- components: swift_frontend=\(inspection.hasSwiftFrontend), clang=\(inspection.hasClang), linker=\(inspection.hasLinker), resource_dir=\(inspection.hasResourceDir), compiler_rt=\(inspection.hasCompilerRT)")
        lines.append("- macros: plugins=\(inspection.macroPluginCount), in_process_plugin_server=\(inspection.hasInProcessPluginServer), os_compat=\(inspection.hasMacroOSCompat)")
        lines.append("- disk_size: \(formatBytes(inspection.diskBytes)) (\(inspection.diskBytes) bytes)")
        if !inspection.issues.isEmpty {
            lines.append("- issues (\(inspection.issues.count)):")
            for issue in inspection.issues {
                lines.append("  • \(issue)")
            }
        }
        lines.append("- is_building: \(buildManager.isBuilding)\(buildManager.buildStatus.isEmpty ? "" : " (\(buildManager.buildStatus))")")
        lines.append("- is_downloading_toolchain: \(toolchainManager.isDownloading) (paused=\(toolchainManager.isDownloadPaused), progress=\(Int((toolchainManager.downloadProgress * 100).rounded()))%)")
        lines.append("- os_proc_available_memory: \(formatMemoryMB(availMem)) (\(availMem) bytes)")
        lines.append("- phys_footprint: \(formatMemoryMB(footprint)) (\(footprint) bytes)")
        lines.append("- physical_memory: \(formatMemoryMB(physMem))")
        lines.append("- memory_cap_mb: \(prefs.memoryCapMB == 0 ? "0 (Auto)" : "\(prefs.memoryCapMB) MB")")
        lines.append("- max_parallel_jobs: \(prefs.maxParallelJobs == 0 ? "0 (Auto)" : "\(prefs.maxParallelJobs)") (effective_jobs=\(prefs.effectiveCompileJobs))")
        lines.append("- global_low_memory_mode: \(prefs.lowMemoryMode)")
        if !prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("- custom_toolchain_url: \(LCAgentKeychain.scrubSecrets(from: prefs.customToolchainURL))")
        }
        lines.append("- default_sdk_version: \(sdkManager.defaultSDKVersion)")
        lines.append("- installed_sdks (\(sdkManager.installedSDKs.count)):")
        if sdkManager.installedSDKs.isEmpty {
            lines.append("  (none installed)")
        } else {
            for sdk in sdkManager.installedSDKs {
                let star = sdk.version == sdkManager.defaultSDKVersion ? " [DEFAULT]" : ""
                lines.append("  - \(sdk.displayName) (\(sdk.version))\(star) | \(formatBytes(sdk.installedBytes)) | tbd_normalized=\(sdk.tbdNormalizedForArm64)")
            }
        }

        if case .resolved(let projectId) = resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true),
           let project = LCStudioProjectStore.loadProject(id: projectId) {
            var settings = buildManager.loadSettings(for: projectId)
            settings.remoteBuilderToken = ""
            let resolvedSDK = sdkManager.resolveSDK(version: settings.sdkVersion)
            let trimmedRemote = settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let remoteURL = trimmedRemote.isEmpty
                ? "(not configured)"
                : LCAgentKeychain.scrubSecrets(from: trimmedRemote)
            lines.append("- project '\(project.name)' (\(project.id)):")
            lines.append("  - target_type: \(settings.targetType.rawValue)")
            lines.append("  - preferred_backend: \(settings.preferredBackend.rawValue)")
            lines.append("  - configured_sdk: \(settings.sdkVersion) (resolved_local=\(resolvedSDK?.version ?? "none"))")
            lines.append("  - remote_builder_url: \(remoteURL)")
            lines.append("  - remote_builder_auth_mode: \(settings.remoteBuilderAuthMode.rawValue)")
            lines.append("  - has_remote_builder_token: \(LCAgentKeychain.hasRemoteBuilderToken(for: projectId))")
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func studioToolchainListReleases(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let repoArg = trimmedArg(args, "repo")
        let repo = repoArg.isEmpty ? LCToolchainManager.defaultReleaseRepo : repoArg

        do {
            let assets = try await LCToolchainManager.shared.fetchAvailableReleases(repo: repo)
            if assets.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "No downloadable LCToolchain release archives found in '\(repo)'."
                )
            }
            var lines: [String] = [
                "Available LCToolchain Releases (\(repo) — \(assets.count) archive(s)):"
            ]
            for (idx, asset) in assets.enumerated() {
                let pub = asset.publishedAt.map { " | published=\($0)" } ?? ""
                lines.append("\(idx + 1). \(asset.tagName) — \(asset.releaseName)\(pub)")
                lines.append("   - asset: \(asset.assetName) (\(formatBytes(asset.sizeBytes)), \(asset.sizeBytes) bytes)")
                lines.append("   - download_url: \(asset.downloadURL)")
                if let shaURL = asset.sha256URL, !shaURL.isEmpty {
                    lines.append("   - sha256_url: \(shaURL)")
                }
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to list toolchain releases for '\(repo)': \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    private static func studioToolchainDownload(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let rawURL = trimmedArg(args, "url")
        let releaseTag = trimmedArg(args, "release_tag")
        let repoArg = trimmedArg(args, "repo")
        let repo = repoArg.isEmpty ? LCToolchainManager.defaultReleaseRepo : repoArg
        var expectedSHA256: String? = {
            let s = trimmedArg(args, "sha256").lowercased()
            return s.isEmpty ? nil : s
        }()

        if let sha = expectedSHA256 {
            let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
            guard sha.count == 64 && sha.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else {
                return errorOutcome("Invalid 'sha256' value. Expected a 64-character hexadecimal SHA-256 digest.")
            }
        }

        let resolvedURLString: String
        var resolvedLabel = "LCToolchain"

        if !rawURL.isEmpty {
            do {
                let validated = try LCAgentEndpointValidator.validate(rawURL)
                resolvedURLString = validated.absoluteString
                resolvedLabel = validated.lastPathComponent
            } catch {
                return errorOutcome("Invalid toolchain download URL: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
            }
        } else {
            progressHandler?("Fetching toolchain releases…", repo)
            do {
                let releases = try await LCToolchainManager.shared.fetchAvailableReleases(repo: repo)
                guard !releases.isEmpty else {
                    return errorOutcome("No downloadable LCToolchain releases found in '\(repo)'. Pass an explicit 'url' or import a local archive via toolchain_import_local.")
                }
                let chosen: LCToolchainReleaseAsset
                if !releaseTag.isEmpty {
                    guard let match = releases.first(where: { $0.tagName.caseInsensitiveCompare(releaseTag) == .orderedSame }) else {
                        let availableTags = releases.map(\.tagName).joined(separator: ", ")
                        return errorOutcome("Toolchain release tag '\(releaseTag)' was not found in '\(repo)'. Available tags: \(availableTags).")
                    }
                    chosen = match
                } else {
                    chosen = releases[0]
                }
                resolvedURLString = chosen.downloadURL
                resolvedLabel = "\(chosen.tagName) (\(chosen.assetName))"

                if expectedSHA256 == nil, let shaURLString = chosen.sha256URL, !shaURLString.isEmpty {
                    expectedSHA256 = await fetchOptionalSHA256Checksum(from: shaURLString)
                }
            } catch {
                return errorOutcome("Failed to resolve toolchain release from '\(repo)': \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
            }
        }

        progressHandler?("Downloading LCToolchain…", resolvedLabel)
        do {
            let inspection = try await LCToolchainManager.shared.downloadAndInstallToolchain(
                from: resolvedURLString,
                expectedSHA256: expectedSHA256
            )
            LCStudioBuildManager.shared.refreshToolchainAvailability()
            progressHandler?("Toolchain installed", inspection.summary)
            return scrubbedCappedOutcome(
                formatToolchainInspection(
                    title: "Downloaded, installed, and signed on-device LCToolchain (\(resolvedLabel)):",
                    inspection: inspection
                ),
                isError: !inspection.isReadyForOnDeviceBuild
            )
        } catch {
            return errorOutcome("Failed to download/install LCToolchain: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    private static func studioToolchainImportLocal(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let rawPath = trimmedArg(args, "path")
        guard !rawPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for toolchain_import_local (.zip or .tar.xz archive inside Documents/, StudioProjects/, AppGroup/, Modules/, or tmp/).")
        }

        let archiveURL: URL
        switch resolveAllowedLocalPath(rawPath) {
        case .resolved(let url): archiveURL = url
        case .failure(let err): return err
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: archiveURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return errorOutcome("Toolchain archive file not found at '\(rawPath)'.")
        }

        progressHandler?("Importing LCToolchain…", archiveURL.lastPathComponent)
        do {
            let inspection = try await LCToolchainManager.shared.importLocalToolchainArchive(from: archiveURL)
            LCStudioBuildManager.shared.refreshToolchainAvailability()
            progressHandler?("Toolchain imported", inspection.summary)
            return scrubbedCappedOutcome(
                formatToolchainInspection(
                    title: "Imported on-device LCToolchain from '\(archiveURL.lastPathComponent)':",
                    inspection: inspection
                ),
                isError: !inspection.isReadyForOnDeviceBuild
            )
        } catch {
            return errorOutcome("Failed to import local toolchain archive: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    private static func studioToolchainResign(
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        progressHandler?("Re-signing LCToolchain…", "Applying stored P12 certificate…")
        do {
            let inspection = try await LCToolchainManager.shared.resignManagedToolchain()
            LCStudioBuildManager.shared.refreshToolchainAvailability()
            progressHandler?("Toolchain re-signed", inspection.summary)
            return scrubbedCappedOutcome(
                formatToolchainInspection(
                    title: "Re-signed managed on-device LCToolchain:",
                    inspection: inspection
                ),
                isError: !inspection.isReadyForOnDeviceBuild
            )
        } catch {
            return errorOutcome("Failed to re-sign managed toolchain: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    private static func studioToolchainVerify(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let customPath = resolveCustomToolchainPath(args: args, prefs: LCBuilderGlobalPreferences.shared)
        let inspection = LCToolchainManager.shared.verifyToolchain(customPath: customPath)
        return scrubbedCappedOutcome(
            formatToolchainInspection(
                title: "LCToolchain Verification Report:",
                inspection: inspection
            ),
            isError: !inspection.isReadyForOnDeviceBuild
        )
    }

    @MainActor
    private static func studioResetBuilderPrefs() -> LCAgentToolExecutionOutcome {
        let prefs = LCBuilderGlobalPreferences.shared
        prefs.resetToDefaults()
        return LCAgentToolExecutionOutcome(
            content: """
            Reset global Builder preferences (LCBuilderGlobalPreferences) to defaults:
            - memory_cap_mb: \(prefs.memoryCapMB) (Auto)
            - max_parallel_jobs: \(prefs.maxParallelJobs) (Auto, effective_jobs=\(prefs.effectiveCompileJobs))
            - global_low_memory_mode: \(prefs.lowMemoryMode)
            - auto_install_built_modules: \(prefs.autoInstallBuiltModules)
            - default_module_folder: (global Modules/)
            - auto_enable_built_modules: \(prefs.autoEnableBuiltModules)
            - default_module_assign_bundle_id: (none)
            - custom_toolchain_url: (not configured)
            - live_lint_enabled: \(prefs.liveLintEnabled)
            - live_typecheck_enabled: \(prefs.liveTypecheckEnabled)
            - live_linux_lint_enabled: \(prefs.liveLinuxLintEnabled)
            """
        )
    }

    @MainActor
    private static func studioToolchainPause() -> LCAgentToolExecutionOutcome {
        let manager = LCToolchainManager.shared
        guard manager.isDownloading else {
            return LCAgentToolExecutionOutcome(content: "No LCToolchain download is currently in progress.")
        }
        if manager.isDownloadPaused {
            return LCAgentToolExecutionOutcome(content: "LCToolchain download is already paused (\(Int((manager.downloadProgress * 100).rounded()))%).")
        }
        manager.pauseDownload()
        return LCAgentToolExecutionOutcome(
            content: "Paused LCToolchain download at \(Int((manager.downloadProgress * 100).rounded()))% (\(manager.statusMessage))."
        )
    }

    @MainActor
    private static func studioToolchainResume() -> LCAgentToolExecutionOutcome {
        let manager = LCToolchainManager.shared
        guard manager.isDownloading else {
            return LCAgentToolExecutionOutcome(content: "No LCToolchain download is currently in progress.")
        }
        if !manager.isDownloadPaused {
            return LCAgentToolExecutionOutcome(content: "LCToolchain download is already running (\(Int((manager.downloadProgress * 100).rounded()))%).")
        }
        manager.resumeDownload()
        return LCAgentToolExecutionOutcome(
            content: "Resumed LCToolchain download from \(Int((manager.downloadProgress * 100).rounded()))% (\(manager.statusMessage))."
        )
    }

    @MainActor
    private static func studioToolchainCancel() -> LCAgentToolExecutionOutcome {
        let manager = LCToolchainManager.shared
        let wasDownloading = manager.isDownloading
        manager.cancelDownload()
        return LCAgentToolExecutionOutcome(
            content: wasDownloading
                ? "Cancelled active LCToolchain download."
                : "Called toolchain cancel (no active LCToolchain download was running)."
        )
    }

    @MainActor
    private static func studioToolchainDelete(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("toolchain_delete")
        }
        if LCStudioBuildManager.shared.isBuilding {
            return errorOutcome("Cannot delete the managed toolchain while a build is in progress. Call cancel_build first.")
        }
        do {
            try LCToolchainManager.shared.deleteManagedToolchain()
            LCStudioBuildManager.shared.refreshToolchainAvailability()
            let updated = LCToolchainManager.shared.refreshInspection()
            return scrubbedCappedOutcome(
                formatToolchainInspection(
                    title: "Deleted managed downloaded LCToolchain. Updated status:",
                    inspection: updated
                )
            )
        } catch {
            return errorOutcome("Failed to delete managed toolchain: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    private static func studioRemoteBuilderScript() -> LCAgentToolExecutionOutcome {
        let script = LCStudioBuildManager.shared.macCompanionServerScript
        let header = """
        Mac Companion LAN Xcode Builder Script (optional remote Mac building):
        Save as `lc_studio_builder.py` on a Mac with Xcode installed and run:
            python3 lc_studio_builder.py --port 8787 --token <secret>
        Then configure the URL in Builder → Settings → Toolchain.

        ```python
        \(script)
        ```
        """
        return scrubbedCappedOutcome(header, maxBytes: max(maxOutputBytes, header.utf8.count + 256))
    }

    @MainActor
    private static func studioOpenBuilder(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let rawTab = trimmedArg(args, "tab").lowercased()
        let tab: LCBuilderTab
        if rawTab.isEmpty {
            tab = .projects
        } else if let parsed = LCBuilderTab(rawValue: rawTab) {
            tab = parsed
        } else {
            return errorOutcome("Invalid tab '\(rawTab)'. Allowed: projects, editor, console, sdks, settings.")
        }

        let explicitProjectId = trimmedArg(args, "project_id")
        let projectId: String?
        if !explicitProjectId.isEmpty {
            guard isSafeSingleComponent(explicitProjectId) else {
                return errorOutcome("Invalid Studio project_id '\(explicitProjectId)'.")
            }
            projectId = explicitProjectId
        } else if let active = activeProjectId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !active.isEmpty, isSafeSingleComponent(active) {
            projectId = active
        } else {
            projectId = nil
        }

        let rawFilePath = trimmedArg(args, "file_path")
        let filePath: String? = rawFilePath.isEmpty ? nil : rawFilePath
        let line: Int? = {
            guard let l = args["line"]?.intValue, l > 0 else { return nil }
            return l
        }()

        DataManager.shared.model.openBuilder(
            tab: tab,
            projectId: projectId,
            filePath: filePath,
            line: line
        )

        var details: [String] = ["tab=\(tab.rawValue)"]
        if let projectId { details.append("project_id=\(projectId)") }
        if let filePath { details.append("file_path=\(filePath)") }
        if let line { details.append("line=\(line)") }
        return LCAgentToolExecutionOutcome(
            content: "Opened LiveContainer Builder (\(details.joined(separator: ", ")))."
        )
    }

    @MainActor
    private static func resolveCustomToolchainPath(
        args: [String: LCJSONValue],
        prefs: LCBuilderGlobalPreferences
    ) -> String? {
        let explicit = trimmedArg(args, "custom_path")
        if !explicit.isEmpty { return explicit }
        let fallbackPath = trimmedArg(args, "path")
        if !fallbackPath.isEmpty { return fallbackPath }
        let prefURL = prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return prefURL.hasPrefix("/") ? prefURL : nil
    }

    @MainActor
    private static func formatToolchainInspection(
        title: String,
        inspection: LCToolchainInspection
    ) -> String {
        var lines: [String] = [
            title,
            "- is_ready_for_on_device_build: \(inspection.isReadyForOnDeviceBuild)",
            "- location: \(inspection.location.rawValue)",
            "- signature_state: \(inspection.signatureState.rawValue)",
            "- has_p12_signing_cert: \(LCToolchainManager.shared.hasP12SigningCertificate())",
            "- summary: \(inspection.summary)"
        ]
        if let fwPath = inspection.frameworkPath {
            lines.append("- framework_path: \(fwPath)")
        }
        if let binPath = inspection.binaryPath {
            lines.append("- binary_path: \(binPath)")
        }
        if let swiftTag = inspection.swiftTag {
            lines.append("- swift_tag: \(swiftTag)")
        }
        if let sdkBuilt = inspection.builtWithSDKVersion {
            lines.append("- built_with_sdk_version: \(sdkBuilt)")
        }
        lines.append("- components: swift_frontend=\(inspection.hasSwiftFrontend), clang=\(inspection.hasClang), linker=\(inspection.hasLinker), resource_dir=\(inspection.hasResourceDir), compiler_rt=\(inspection.hasCompilerRT)")
        lines.append("- macros: plugins=\(inspection.macroPluginCount), in_process_plugin_server=\(inspection.hasInProcessPluginServer), os_compat=\(inspection.hasMacroOSCompat)")
        lines.append("- disk_size: \(formatBytes(inspection.diskBytes)) (\(inspection.diskBytes) bytes)")
        if !inspection.issues.isEmpty {
            lines.append("- issues (\(inspection.issues.count)):")
            for issue in inspection.issues {
                lines.append("  • \(issue)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func fetchOptionalSHA256Checksum(from urlString: String) async -> String? {
        guard let url = try? LCAgentEndpointValidator.validate(urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("LiveContainer-Agent", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        for token in text.components(separatedBy: .whitespacesAndNewlines) {
            let lower = token.lowercased()
            if lower.count == 64 && lower.unicodeScalars.allSatisfy({ hexChars.contains($0) }) {
                return lower
            }
        }
        return nil
    }

    @MainActor
    private static func studioTestRemoteBuilder(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            return errorOutcome("Studio project '\(projectId)' was not found.")
        }

        let buildManager = LCStudioBuildManager.shared
        var settings = buildManager.loadSettings(for: projectId)
        settings.remoteBuilderToken = ""

        do {
            // LCRemoteBuilderAdapter.testConnection enforces a 15s request timeout and reads Keychain internally.
            let result = try await buildManager.testRemoteBuilderConnection(
                settings: settings,
                projectId: projectId,
                tokenOverride: nil
            )
            var lines: [String] = [
                "Remote Builder Test for '\(project.name)':",
                "- ok: \(result.ok)",
                "- latency_ms: \(result.latencyMs)",
                "- message: \(result.message)"
            ]
            if let xcode = result.xcodeVersion {
                lines.append("- xcode_version: \(xcode)")
            }
            if !result.availableSDKs.isEmpty {
                lines.append("- available_sdks: \(result.availableSDKs.joined(separator: ", "))")
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"), isError: !result.ok)
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioBuildWithMode(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            return errorOutcome("Studio project '\(projectId)' was not found.")
        }

        let rawMode = trimmedArg(args, "mode").lowercased()
        let launchMode: LCStudioLaunchMode
        switch rawMode {
        case "", "build_only", "buildonly":
            launchMode = .buildOnly
        case "install_only", "installonly", "install":
            launchMode = .installOnly
        case "install_and_stage", "installandstage", "stage":
            launchMode = .installAndStage
        case "install_and_multitask", "installandmultitask", "run", "multitask":
            launchMode = .installAndMultitask
        case "install_and_debug_studio", "installanddebugstudio", "debug":
            launchMode = .installAndDebugStudio
        case "run_in_linux", "runinlinux", "linux":
            launchMode = .runInLinux
        default:
            return errorOutcome("Invalid mode '\(rawMode)'. Allowed: build_only, install_only, install_and_stage, install_and_multitask, install_and_debug_studio, run_in_linux.")
        }

        let rawConfig = trimmedArg(args, "configuration").lowercased()
        let optimizationOverride: String?
        switch rawConfig {
        case "":
            optimizationOverride = nil
        case "debug", "release", "size":
            optimizationOverride = rawConfig
        default:
            return errorOutcome("Invalid configuration '\(rawConfig)'. Allowed: debug, release, size.")
        }

        let clean = args["clean"]?.boolValue ?? false
        let maxCompileJobsOverride: Int? = {
            guard let jobs = args["max_compile_jobs"]?.intValue, jobs > 0 else { return nil }
            return max(1, min(jobs, 4))
        }()
        let attachDebug = args["attach_debug"]?.boolValue ?? (launchMode == .installAndDebugStudio || launchMode == .installAndStage)
        let showFloatingOverlay = args["show_floating_overlay"]?.boolValue ?? (launchMode == .installAndStage || launchMode == .installAndMultitask)

        let buildManager = LCStudioBuildManager.shared
        let progressTask: Task<Void, Never>?
        if let progressHandler {
            progressHandler("Building \(project.name)…", "Starting \(launchMode.displayName)…")
            progressTask = Task { @MainActor in
                var lastStatus = ""
                while !Task.isCancelled {
                    let status = buildManager.buildStatus
                    if !status.isEmpty && status != lastStatus {
                        lastStatus = status
                        progressHandler("Building \(project.name)…", status)
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        } else {
            progressTask = nil
        }
        defer { progressTask?.cancel() }

        let result = await buildManager.performBuild(
            projectId: projectId,
            launchMode: launchMode,
            optimizationOverride: optimizationOverride,
            clean: clean,
            maxCompileJobsOverride: maxCompileJobsOverride,
            attachDebug: attachDebug,
            showFloatingOverlay: showFloatingOverlay
        )
        progressHandler?("Build finished", result.summaryText)

        var lines: [String] = [
            result.summaryText,
            "- project_id: \(result.projectId)",
            "- succeeded: \(result.succeeded)",
            "- mode: \(launchMode.rawValue)",
            "- clean: \(clean)",
            "- backend: \(result.backendUsed)",
            "- sdk: iOS \(result.sdkVersion) (min iOS \(result.minimumIOSVersion))",
            "- duration_seconds: \(String(format: "%.2f", max(0, result.durationSeconds)))"
        ]
        if result.compiledFileCount > 0 || result.cachedObjectCount > 0 {
            lines.append("- incremental_cache: compiled=\(result.compiledFileCount), cached=\(result.cachedObjectCount)")
        }
        if result.memoryBeforeBytes > 0 || result.memoryAfterBytes > 0 {
            lines.append("- memory_footprint: \(formatMemoryMB(result.memoryBeforeBytes)) -> \(formatMemoryMB(result.memoryAfterBytes))")
        }
        if let appPath = result.outputAppPath { lines.append("- output_app_path: \(appPath)") }
        if let dylibPath = result.outputDylibPath { lines.append("- output_dylib_path: \(dylibPath)") }
        if let fwPath = result.outputFrameworkPath { lines.append("- output_framework_path: \(fwPath)") }
        if let ipaPath = result.outputIPAPath { lines.append("- output_ipa_path: \(ipaPath)") }
        if let bundleId = result.installedBundleId { lines.append("- installed_bundle_id: \(bundleId)") }
        if !result.phaseTimings.isEmpty {
            let phaseText = result.phaseTimings.map { "\($0.name)=\(String(format: "%.2fs", $0.durationSeconds))" }.joined(separator: ", ")
            lines.append("- phases: \(phaseText)")
        }

        if !result.diagnostics.isEmpty {
            lines.append("- diagnostics (\(result.errorCount) error(s), \(result.warningCount) warning(s)):")
            for diag in result.diagnostics.prefix(40) {
                let loc = diag.locationText.map { "\($0): " } ?? ""
                lines.append("  [\(diag.severity.rawValue)] \(loc)\(diag.message)")
            }
            if result.diagnostics.count > 40 {
                lines.append("  … (\(result.diagnostics.count - 40) more diagnostic(s); call studio_manage(action: 'diagnostics'))")
            }
        } else if !result.succeeded && !result.rawLog.isEmpty {
            lines.append("")
            lines.append("Build log tail:")
            lines.append(tailLines(of: result.rawLog, maxLines: 60))
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"), isError: !result.succeeded)
    }

    @MainActor
    private static func studioBuildAndInstallModule(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            return errorOutcome("Studio project '\(projectId)' was not found.")
        }

        let buildManager = LCStudioBuildManager.shared
        let settings = buildManager.loadSettings(for: projectId)
        guard settings.targetType == .moduleDylib else {
            return errorOutcome("Studio project '\(project.name)' has target_type='\(settings.targetType.rawValue)'. Update target_type to 'module_dylib' via studio_manage(action: 'update_settings') before calling build_and_install_module.")
        }

        let rawConfig = trimmedArg(args, "configuration").lowercased()
        let optimizationOverride: String?
        switch rawConfig {
        case "":
            optimizationOverride = nil
        case "debug", "release", "size":
            optimizationOverride = rawConfig
        default:
            return errorOutcome("Invalid configuration '\(rawConfig)'. Allowed: debug, release, size.")
        }

        let clean = args["clean"]?.boolValue ?? false
        let maxCompileJobsOverride: Int? = {
            guard let jobs = args["max_compile_jobs"]?.intValue, jobs > 0 else { return nil }
            return max(1, min(jobs, 4))
        }()

        let rawRelaunchMode = trimmedArg(args, "relaunch_mode").lowercased()
        let relaunchMode: LCLiveLaunchMode?
        switch rawRelaunchMode {
        case "", "none":
            relaunchMode = nil
        case "stage":
            relaunchMode = .stage
        case "multitask":
            relaunchMode = .multitask
        default:
            return errorOutcome("Invalid relaunch_mode '\(rawRelaunchMode)'. Allowed: none, stage, multitask.")
        }
        let attachDebug = args["attach_debug"]?.boolValue ?? true
        let showFloatingOverlay = args["show_floating_overlay"]?.boolValue ?? true

        let requestedFolder = trimmedArg(args, "module_folder")
        if !requestedFolder.isEmpty && !isSafeSingleComponent(requestedFolder) {
            return errorOutcome("Invalid 'module_folder' value '\(requestedFolder)'. Must be a single safe folder name.")
        }

        let explicitBundleId = trimmedArg(args, "bundle_id")
        let fallbackBundleId = LCBuilderGlobalPreferences.shared.defaultModuleAssignBundleID
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let targetBundleId = !explicitBundleId.isEmpty ? explicitBundleId : (relaunchMode != nil ? fallbackBundleId : "")
        var targetApp: LCAppModel? = nil
        if !targetBundleId.isEmpty {
            let model = DataManager.shared.model
            let allApps = model.apps + model.hiddenApps
            targetApp = allApps.first { app in
                let bid = app.appInfo.bundleIdentifier() ?? ""
                let rel = app.appInfo.relativeBundlePath ?? ""
                return bid.caseInsensitiveCompare(targetBundleId) == .orderedSame
                    || rel.caseInsensitiveCompare(targetBundleId) == .orderedSame
            }
            guard targetApp != nil else {
                return errorOutcome("Installed app matching bundle_id '\(targetBundleId)' was not found.")
            }
        } else if relaunchMode != nil {
            return errorOutcome("relaunch_mode='\(rawRelaunchMode)' requires 'bundle_id' (or a default_module_assign_bundle_id in global Builder preferences).")
        }

        let progressTask: Task<Void, Never>?
        if let progressHandler {
            progressHandler("Building module \(project.name)…", "Compiling module_dylib…")
            progressTask = Task { @MainActor in
                var lastStatus = ""
                while !Task.isCancelled {
                    let status = buildManager.buildStatus
                    if !status.isEmpty && status != lastStatus {
                        lastStatus = status
                        progressHandler("Building module \(project.name)…", status)
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        } else {
            progressTask = nil
        }
        defer { progressTask?.cancel() }

        let result = await buildManager.performBuild(
            projectId: projectId,
            launchMode: .buildOnly,
            optimizationOverride: optimizationOverride,
            clean: clean,
            maxCompileJobsOverride: maxCompileJobsOverride,
            attachDebug: false,
            showFloatingOverlay: false
        )

        guard result.succeeded else {
            progressHandler?("Module build failed", result.summaryText)
            var lines: [String] = [
                result.summaryText,
                "- project_id: \(result.projectId)",
                "- succeeded: false",
                "- backend: \(result.backendUsed)",
                "- sdk: iOS \(result.sdkVersion) (min iOS \(result.minimumIOSVersion))"
            ]
            if !result.diagnostics.isEmpty {
                lines.append("- diagnostics (\(result.errorCount) error(s), \(result.warningCount) warning(s)):")
                for diag in result.diagnostics.prefix(40) {
                    let loc = diag.locationText.map { "\($0): " } ?? ""
                    lines.append("  [\(diag.severity.rawValue)] \(loc)\(diag.message)")
                }
            } else if !result.rawLog.isEmpty {
                lines.append("")
                lines.append("Build log tail:")
                lines.append(tailLines(of: result.rawLog, maxLines: 60))
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"), isError: true)
        }

        guard let outputDylibPath = result.outputDylibPath, !outputDylibPath.isEmpty else {
            return errorOutcome("Module build succeeded, but no output .dylib artifact path was produced.")
        }

        let sourceURL = URL(fileURLWithPath: outputDylibPath)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            return errorOutcome("Compiled module dylib was not found at '\(outputDylibPath)'.")
        }

        let assignedFolder: String? = {
            if !requestedFolder.isEmpty {
                return requestedFolder
            }
            let prefFolder = LCBuilderGlobalPreferences.shared.defaultModuleFolder
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let app = targetApp {
                let existing = (app.uiModuleFolder ?? app.appInfo.moduleFolder ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !existing.isEmpty && isSafeSingleComponent(existing) {
                    return existing
                }
                if !prefFolder.isEmpty && isSafeSingleComponent(prefFolder) {
                    return prefFolder
                }
                return sanitizeModuleFolderName(project.name)
            }
            if !prefFolder.isEmpty && isSafeSingleComponent(prefFolder) {
                return prefFolder
            }
            return nil
        }()

        let modulesRoot = LCPath.modulePath
        let destDir: URL
        if let assignedFolder {
            destDir = modulesRoot.appendingPathComponent(assignedFolder, isDirectory: true)
        } else {
            destDir = modulesRoot
        }
        let destURL = destDir.appendingPathComponent(sourceURL.lastPathComponent)

        progressHandler?("Installing module…", "Copying & signing \(sourceURL.lastPathComponent)…")
        var patchWarnings: [String] = []
        do {
            let canonicalSrc = sourceURL.resolvingSymlinksInPath().standardizedFileURL.path
            let canonicalDest = destURL.resolvingSymlinksInPath().standardizedFileURL.path
            let canonicalGlobalRoot = modulesRoot.resolvingSymlinksInPath().standardizedFileURL.path

            if canonicalSrc != canonicalDest {
                try await lcRunOffMain {
                    let fm = FileManager.default
                    try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
                    if fm.fileExists(atPath: destURL.path) {
                        try fm.removeItem(at: destURL)
                    }
                    try fm.copyItem(at: sourceURL, to: destURL)
                    // If performBuild already installed a copy directly in Modules/ root while we
                    // targeted a specific subfolder, remove the duplicate global copy to avoid double-injection.
                    if assignedFolder != nil,
                       sourceURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == canonicalGlobalRoot {
                        try? fm.removeItem(at: sourceURL)
                    }
                }
                patchWarnings = try await LCModuleInstallService.patchAndSignCopiedModules(
                    at: [destURL],
                    in: destDir
                )
            } else {
                patchWarnings = try await LCModuleInstallService.patchAndSignCopiedModules(
                    at: [destURL],
                    in: destDir
                )
            }

            if let app = targetApp, let assignedFolder {
                app.uiModuleFolder = assignedFolder
                app.appInfo.save()
            }

            // Refresh shared module folder catalog and notify Modules UI.
            if let entries = try? FileManager.default.contentsOfDirectory(atPath: modulesRoot.path) {
                var folders: [String] = []
                for entry in entries {
                    var isDir: ObjCBool = false
                    let full = modulesRoot.appendingPathComponent(entry)
                    if FileManager.default.fileExists(atPath: full.path, isDirectory: &isDir),
                       isDir.boolValue,
                       !entry.hasPrefix(".") {
                        folders.append(entry)
                    }
                }
                DataManager.shared.model.moduleFolderNames = folders.sorted {
                    $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
                }
            }
            NotificationCenter.default.post(name: LCModuleInstallService.modulesNotificationName, object: nil)
        } catch {
            return errorOutcome("Module built, but failed to install/sign into \(destDir.path): \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }

        // Optional one-turn target app relaunch in Stage or Multitask mode so the newly signed dylib loads cleanly.
        var relaunchSummary: LCLiveLaunchResult? = nil
        if let relaunchMode, let app = targetApp {
            progressHandler?("Relaunching \(app.displayName)…", "Restarting in \(relaunchMode.rawValue) mode…")
            let terminatedRunning = terminateRunningVirtualAppIfPresent(app: app)
            if terminatedRunning {
                try? await Task.sleep(for: .milliseconds(350))
            }
            relaunchSummary = await LCLiveRuntimeLauncher.launch(
                app: app,
                mode: relaunchMode,
                attachDebug: attachDebug,
                allowStandaloneRestart: false,
                showFloatingAgentOverlay: showFloatingOverlay
            )
        }

        progressHandler?("Module ready", destURL.lastPathComponent)

        let relInstalledPath = assignedFolder.map { "Modules/\($0)/\(destURL.lastPathComponent)" }
            ?? "Modules/\(destURL.lastPathComponent)"
        var lines: [String] = [
            "Built and installed module dylib '\(destURL.lastPathComponent)':",
            "- project_id: \(result.projectId)",
            "- backend: \(result.backendUsed)",
            "- sdk: iOS \(result.sdkVersion) (min iOS \(result.minimumIOSVersion))",
            "- duration_seconds: \(String(format: "%.2f", max(0, result.durationSeconds)))",
            "- installed_path: \(destURL.path)",
            "- modules_relative_path: \(relInstalledPath)",
            "- size: \(formatBytes(fileByteSize(at: destURL)))"
        ]
        if let assignedFolder {
            lines.append("- module_folder: \(assignedFolder)")
        } else {
            lines.append("- module_folder: (global Modules/)")
        }
        if let app = targetApp, let assignedFolder {
            let bid = app.appInfo.bundleIdentifier() ?? targetBundleId
            lines.append("- assigned_app: \(app.displayName) (\(bid)) -> moduleFolder='\(assignedFolder)'")
        }
        if !patchWarnings.isEmpty {
            lines.append("- signing_warnings: \(patchWarnings.joined(separator: "; "))")
        }
        if let relaunch = relaunchSummary {
            lines.append("- relaunch_ok: \(relaunch.ok)")
            lines.append("- relaunch_mode: \(relaunch.modeUsed)")
            if let pid = relaunch.pid {
                lines.append("- relaunch_pid: \(pid)")
            }
            lines.append("- relaunch_message: \(relaunch.message)")
        }
        let overallError = (relaunchSummary?.ok == false)
        return scrubbedCappedOutcome(lines.joined(separator: "\n"), isError: overallError)
    }

    @MainActor
    private static func terminateRunningVirtualAppIfPresent(app: LCAppModel) -> Bool {
        let dockManager = MultitaskDockManager.shared
        let containerUUIDs = Set(app.uiContainers.map(\.folderName))
        let targetBundleId = app.appInfo.bundleIdentifier() ?? ""

        let matchingApps = dockManager.apps.filter { dockApp in
            guard dockApp.view != nil else { return false }
            if containerUUIDs.contains(dockApp.appUUID) { return true }
            let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController
            let sceneBundle = decoratedVC?.appSceneVC?.bundleId ?? dockApp.appInfo?.bundleIdentifier() ?? ""
            if !targetBundleId.isEmpty && sceneBundle.caseInsensitiveCompare(targetBundleId) == .orderedSame {
                return true
            }
            return false
        }

        guard !matchingApps.isEmpty else { return false }
        for dockApp in matchingApps {
            let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController
            if let decoratedVC {
                let closeSelector = NSSelectorFromString("closeWindow")
                if decoratedVC.responds(to: closeSelector) {
                    _ = decoratedVC.perform(closeSelector)
                } else {
                    decoratedVC.appSceneVC?.terminate()
                    dockManager.removeRunningApp(dockApp.appUUID)
                }
            } else {
                dockManager.removeRunningApp(dockApp.appUUID)
            }
        }
        return true
    }

    private static func sanitizeModuleFolderName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let collapsed = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_-. "))
        return collapsed.isEmpty ? "StudioModule" : String(collapsed.prefix(48))
    }

    @MainActor
    private static func studioCancelBuild() -> LCAgentToolExecutionOutcome {
        let buildManager = LCStudioBuildManager.shared
        guard buildManager.isBuilding else {
            return LCAgentToolExecutionOutcome(content: "No Studio build is currently running.")
        }
        buildManager.cancelBuild()
        return LCAgentToolExecutionOutcome(content: "Requested cancellation of the active Studio build.")
    }

    @MainActor
    private static func studioDiagnostics(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        let buildManager = LCStudioBuildManager.shared
        guard let result = buildManager.lastBuildByProject[projectId] else {
            return LCAgentToolExecutionOutcome(
                content: "No build result recorded in this session for project '\(projectId)'."
            )
        }

        let filePathArg = trimmedArg(args, "file_path")
        let severityArg = trimmedArg(args, "severity").lowercased()
        let severityFilter: LCStudioDiagnosticSeverity?
        switch severityArg {
        case "", "all":
            severityFilter = nil
        case "error", "warning", "note":
            severityFilter = LCStudioDiagnosticSeverity(rawValue: severityArg)
        default:
            return errorOutcome("Invalid severity '\(severityArg)'. Allowed: all, error, warning, note.")
        }

        var items = buildManager.diagnostics(for: projectId, filePath: filePathArg.isEmpty ? nil : filePathArg)
        if let severityFilter {
            items = items.filter { $0.severity == severityFilter }
        }

        var lines: [String] = [
            "Diagnostics for '\(projectId)' (succeeded=\(result.succeeded), errors=\(result.errorCount), warnings=\(result.warningCount), backend=\(result.backendUsed), at=\(formatDate(result.timestamp))):"
        ]
        if items.isEmpty {
            lines.append("(no matching diagnostics)")
        } else {
            for diag in items.prefix(100) {
                let loc = diag.locationText.map { "\($0): " } ?? ""
                lines.append("- [\(diag.severity.rawValue)] \(loc)\(diag.message)")
            }
            if items.count > 100 {
                lines.append("… (\(items.count - 100) more diagnostic(s) omitted)")
            }
        }

        let includeRawLog = args["include_raw_log"]?.boolValue ?? false
        if includeRawLog {
            let rawLines = result.rawLog
                .replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map(String.init)
            let totalLogLines = rawLines.count
            let offset = max(0, args["log_offset"]?.intValue ?? 0)
            let limit = min(max(1, args["log_limit"]?.intValue ?? 200), 500)
            lines.append("")
            if rawLines.isEmpty || offset >= totalLogLines {
                lines.append("Raw build log (total_lines=\(totalLogLines), offset=\(offset)): (empty range)")
            } else {
                let end = min(totalLogLines, offset + limit)
                lines.append("Raw build log (lines \(offset + 1)-\(end) of \(totalLogLines)):")
                for idx in offset..<end {
                    lines.append("\(idx + 1) | \(rawLines[idx])")
                }
                if end < totalLogLines {
                    lines.append("… (\(totalLogLines - end) more line(s); pass log_offset=\(end))")
                }
            }
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func studioExportArtifact(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            return errorOutcome("Studio project '\(projectId)' was not found.")
        }

        let artifactArg = trimmedArg(args, "artifact").lowercased()
        let allowedArtifacts: Set<String> = ["", "auto", "ipa", "dylib", "framework", "deb", "deb_rootful", "project_zip"]
        guard allowedArtifacts.contains(artifactArg) else {
            return errorOutcome("Invalid artifact '\(artifactArg)'. Allowed: auto, ipa, dylib, framework, deb, deb_rootful, project_zip.")
        }
        let resolvedArtifact: String
        if artifactArg.isEmpty || artifactArg == "auto" {
            let settings = LCStudioBuildManager.shared.loadSettings(for: projectId)
            switch settings.targetType {
            case .app:
                resolvedArtifact = "ipa"
            case .moduleDylib:
                resolvedArtifact = "dylib"
            case .framework:
                resolvedArtifact = "framework"
            case .swiftTests:
                resolvedArtifact = "project_zip"
            case .python, .webApp:
                resolvedArtifact = "project_zip"
            }
        } else {
            resolvedArtifact = artifactArg
        }

        progressHandler?("Exporting artifact…", "\(project.name) (\(resolvedArtifact))")
        do {
            let exportedURL = try await LCStudioBuildManager.shared.exportArtifact(
                projectId: projectId,
                artifact: resolvedArtifact
            )
            let bytes = fileByteSize(at: exportedURL)
            progressHandler?("Exported artifact", exportedURL.lastPathComponent)
            return scrubbedCappedOutcome(
                """
                Exported Studio build artifact for '\(project.name)':
                - project_id: \(project.id)
                - artifact: \(resolvedArtifact)
                - path: \(exportedURL.path)
                - file_name: \(exportedURL.lastPathComponent)
                - size: \(formatBytes(bytes)) (\(bytes) bytes)
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioCacheManage(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let cacheActionRaw = trimmedArg(args, "cache_action").lowercased()
        let cacheAction = cacheActionRaw.isEmpty ? "status" : cacheActionRaw
        guard cacheAction == "status" || cacheAction == "clean" else {
            return errorOutcome("Invalid cache_action '\(cacheActionRaw)'. Allowed: status, clean.")
        }

        let explicitProjectId = trimmedArg(args, "project_id")
        let effectiveProjectId: String? = {
            if !explicitProjectId.isEmpty && isSafeSingleComponent(explicitProjectId) {
                return explicitProjectId
            }
            if let active = activeProjectId?.trimmingCharacters(in: .whitespacesAndNewlines),
               !active.isEmpty, isSafeSingleComponent(active) {
                return active
            }
            return nil
        }()

        // Optional global memory/parallelism preference updates (safe alongside status or clean).
        let prefs = LCBuilderGlobalPreferences.shared
        var prefUpdates: [String] = []
        if let capMB = args["memory_cap_mb"]?.intValue {
            let clamped = max(0, min(capMB, 4096))
            let before = prefs.memoryCapMB
            prefs.memoryCapMB = clamped
            prefUpdates.append("memory_cap_mb: \(before) -> \(clamped)")
        }
        if let jobs = args["max_compile_jobs"]?.intValue {
            let clamped = max(0, min(jobs, 4))
            let before = prefs.maxParallelJobs
            prefs.maxParallelJobs = clamped
            prefUpdates.append("max_parallel_jobs: \(before) -> \(clamped)")
        }
        if let lowMem = args["low_memory_mode"]?.boolValue {
            let before = prefs.lowMemoryMode
            prefs.lowMemoryMode = lowMem
            prefUpdates.append("low_memory_mode: \(before) -> \(lowMem)")
        }

        let buildManager = LCStudioBuildManager.shared
        var lines: [String] = []

        if cacheAction == "clean" {
            guard isConfirmed(args) else {
                return confirmRequiredOutcome("cache_manage(cache_action: 'clean')")
            }
            let rawScope = trimmedArg(args, "scope").lowercased()
            guard let scope = LCStudioCacheScope(rawValue: rawScope.isEmpty ? "project_build" : rawScope) else {
                return errorOutcome("Invalid scope '\(rawScope)'. Allowed: project_build, all_project_builds, module_cache, exports, toolchain_temp, all.")
            }
            if scope == .projectBuild && effectiveProjectId == nil {
                return errorOutcome("scope='project_build' requires 'project_id' or an active Studio project.")
            }
            let sdkVersionArg = trimmedArg(args, "sdk_version")
            let freedBytes: Int64
            do {
                freedBytes = try await buildManager.cleanCaches(
                    scope: scope,
                    projectId: effectiveProjectId,
                    sdkVersion: sdkVersionArg.isEmpty ? nil : sdkVersionArg
                )
            } catch {
                return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
            }
            lines.append("Cleaned Studio cache scope '\(scope.rawValue)' (freed \(formatBytes(freedBytes))).")
        }

        let report = await buildManager.inspectCacheStatus(projectId: effectiveProjectId)
        lines.append("Studio Cache & Memory Report:")
        if !prefUpdates.isEmpty {
            lines.append("- updated_global_preferences: \(prefUpdates.joined(separator: ", "))")
        }
        lines.append("- total_storage: \(formatBytes(report.totalStorageBytes)) (reclaimable_caches=\(formatBytes(report.totalReclaimableCacheBytes)))")
        lines.append("- sdks_total: \(formatBytes(report.sdksTotalBytes))")
        lines.append("- module_cache: \(formatBytes(report.moduleCacheBytes))")
        lines.append("- all_project_builds: \(formatBytes(report.projectBuildsBytes))")
        if let selectedBytes = report.selectedProjectBuildBytes, let pid = effectiveProjectId {
            lines.append("- selected_project_build (\(pid)): \(formatBytes(selectedBytes))")
        }
        lines.append("- exports: \(formatBytes(report.exportsBytes))")
        lines.append("- toolchain_storage: \(formatBytes(report.toolchainBytes))")
        lines.append("- os_proc_available_memory: \(formatMemoryMB(report.availableMemoryBytes))")
        lines.append("- phys_footprint: \(formatMemoryMB(report.currentFootprintBytes))")
        lines.append("- physical_memory: \(formatMemoryMB(report.physicalMemoryBytes))")
        lines.append("- global_memory_cap_mb: \(prefs.memoryCapMB == 0 ? "0 (Auto)" : "\(prefs.memoryCapMB) MB") | max_parallel_jobs=\(prefs.maxParallelJobs) (effective=\(prefs.effectiveCompileJobs)) | low_memory_mode=\(prefs.lowMemoryMode)")

        if !report.perSDKBytes.isEmpty {
            lines.append("- per_sdk (\(report.perSDKBytes.count)):")
            for entry in report.perSDKBytes {
                lines.append("  - iOS \(entry.version): sdk=\(formatBytes(entry.sdkBytes)), module_cache=\(formatBytes(entry.cacheBytes))")
            }
        }
        if !report.perProjectBuildBytes.isEmpty {
            lines.append("- per_project_builds (\(report.perProjectBuildBytes.count)):")
            for entry in report.perProjectBuildBytes.prefix(20) {
                lines.append("  - \(entry.name) (\(entry.projectId)): \(formatBytes(entry.bytes))")
            }
            if report.perProjectBuildBytes.count > 20 {
                lines.append("  … (\(report.perProjectBuildBytes.count - 20) more project(s))")
            }
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func studioExportZip(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) async -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        do {
            let zipURL = try await LCStudioBuildManager.shared.exportProjectZip(projectId: projectId)
            let size = formatBytes(fileByteSize(at: zipURL))
            return LCAgentToolExecutionOutcome(
                content: "Exported Studio project '\(projectId)' ZIP:\n- path: \(zipURL.path)\n- size: \(size)"
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioImportZip(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let rawPath = trimmedArg(args, "path")
        guard !rawPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for import_zip.")
        }

        let zipURL: URL
        switch resolveAllowedLocalPath(rawPath) {
        case .resolved(let url): zipURL = url
        case .failure(let err): return err
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: zipURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return errorOutcome("Archive file not found at '\(rawPath)'.")
        }

        do {
            let imported = try await LCStudioBuildManager.shared.importProjectZip(from: zipURL)
            let fileCount = LCStudioProjectStore.listRelativeFiles(projectId: imported.id).count
            return LCAgentToolExecutionOutcome(
                content: """
                Imported Studio project '\(imported.name)':
                - project_id: \(imported.id)
                - bundle_identifier: \(imported.bundleIdentifier)
                - sdk_version: \(imported.sdkVersion) (min iOS \(imported.minimumIOSVersion))
                - files: \(fileCount)
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioImportGitHub(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let rawURL = trimmedArg(args, "repo_url")
        guard !rawURL.isEmpty else {
            return errorOutcome("Missing required parameter 'repo_url' for import_github.")
        }

        guard let validatedURL = validateGitHubHTTPSURL(rawURL) else {
            let safeURL = LCAgentKeychain.scrubSecrets(from: rawURL)
            return errorOutcome("Invalid repo_url '\(safeURL)'. Must be an https://github.com/<owner>/<repo> URL without embedded credentials.")
        }

        let branchArg = trimmedArg(args, "branch")
        let branch: String? = branchArg.isEmpty ? nil : branchArg

        do {
            let imported = try await LCStudioBuildManager.shared.importProjectFromGitHub(
                repoURLString: validatedURL.absoluteString,
                branch: branch,
                token: nil
            )
            let fileCount = LCStudioProjectStore.listRelativeFiles(projectId: imported.id).count
            return LCAgentToolExecutionOutcome(
                content: """
                Imported Studio project '\(imported.name)' from GitHub:
                - project_id: \(imported.id)
                - bundle_identifier: \(imported.bundleIdentifier)
                - sdk_version: \(imported.sdkVersion) (min iOS \(imported.minimumIOSVersion))
                - files: \(fileCount)
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func clampMinimumIOSVersion(
        _ candidate: String,
        forSDK sdkVersion: String,
        sdkManager: LCSDKManager
    ) -> String {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = sdkManager.validDeploymentTargets(for: sdkVersion)
        let sdkTrimmed = sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines)

        if valid.isEmpty {
            if !sdkTrimmed.isEmpty && LCSDKManager.compareVersions(trimmed, sdkTrimmed) == .orderedDescending {
                return sdkTrimmed
            }
            return trimmed.isEmpty ? "17.0" : trimmed
        }
        if valid.contains(trimmed) {
            return trimmed
        }
        guard let first = valid.first, let last = valid.last else {
            return trimmed.isEmpty ? "17.0" : trimmed
        }
        if trimmed.isEmpty {
            return first
        }
        if LCSDKManager.compareVersions(trimmed, last) == .orderedDescending {
            return last
        }
        if LCSDKManager.compareVersions(trimmed, first) == .orderedAscending {
            return first
        }
        return valid.last(where: { LCSDKManager.compareVersions($0, trimmed) != .orderedDescending }) ?? first
    }

    private static func parseToolchainBackendKind(_ raw: String) -> LCStudioToolchainBackendKind? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let exact = LCStudioToolchainBackendKind(rawValue: lower) {
            return exact
        }
        switch lower {
        case "auto":
            return .auto
        case "on_device", "ondevice", "local":
            return .onDevice
        case "remote_builder", "remote_mac", "remotemac", "remotebuilder", "remote":
            return .remoteBuilder
        case "custom", "custom_toolchain":
            return .custom
        default:
            return nil
        }
    }

    private static func parseRemoteBuilderAuthMode(_ raw: String) -> LCAgentAuthMode? {
        if let exact = LCAgentAuthMode(rawValue: raw), LCAgentAuthMode.remoteBuilderCases.contains(exact) {
            return exact
        }
        switch raw.lowercased() {
        case "none": return LCAgentAuthMode.none
        case "bearer": return .bearer
        case "xapikey", "x-api-key", "x_api_key": return .xAPIKey
        case "customheader", "custom_header", "custom": return .customHeader
        default: return nil
        }
    }

    private static func formatMemoryMB(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / Double(1024 * 1024)
        return String(format: "%.1f MB", mb)
    }

    private static func formatJSONValueCompact(_ value: LCJSONValue) -> String {
        if let data = try? JSONEncoder().encode(value),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "\(value)"
    }

    // MARK: - 2. dumps_manage

    @MainActor
    private static func executeDumpsManage(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "list_headers":
            return await dumpsListHeaders(args: args)
        case "prune_caches":
            return await dumpsPruneCaches(args: args)
        case "keep_latest":
            return await dumpsKeepLatest(args: args)
        case "delete_older_than":
            return await dumpsDeleteOlderThan(args: args)
        case "export_zip":
            return await dumpsExportZip(args: args)
        case "cancel":
            return dumpsCancel()
        default:
            return errorOutcome("Unknown dumps_manage action '\(action)'.")
        }
    }

    @MainActor
    private static func dumpsListHeaders(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let dumpId = trimmedArg(args, "dump_id")
        guard isSafeSingleComponent(dumpId) else {
            return errorOutcome("Missing or invalid required parameter 'dump_id'.")
        }

        let requestedSlug = trimmedArg(args, "target_slug")
        if !requestedSlug.isEmpty && !isSafeSingleComponent(requestedSlug) {
            return errorOutcome("Invalid 'target_slug' value '\(requestedSlug)'.")
        }

        let filter = trimmedArg(args, "filter")
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)
        let offset = max(0, args["offset"]?.intValue ?? 0)

        let store = LCDumpStore.shared
        do {
            let manifest = try await store.loadManifest(dumpId: dumpId)
            let resolvedSlug: String
            if !requestedSlug.isEmpty {
                resolvedSlug = requestedSlug
            } else if let first = manifest.targets.first?.slug {
                resolvedSlug = first
            } else {
                return LCAgentToolExecutionOutcome(content: "Dump '\(dumpId)' contains no targets.")
            }

            let allHeaders = try await store.listHeaders(dumpId: dumpId, targetSlug: resolvedSlug)
            let filtered: [LCDumpHeaderListItem]
            if filter.isEmpty {
                filtered = allHeaders
            } else {
                filtered = allHeaders.filter { item in
                    item.name.localizedCaseInsensitiveContains(filter)
                        || item.kind.localizedCaseInsensitiveContains(filter)
                        || item.subtitle.localizedCaseInsensitiveContains(filter)
                        || item.relativePath.localizedCaseInsensitiveContains(filter)
                }
            }

            if filtered.isEmpty {
                let targetNote = manifest.targets.count > 1
                    ? " (targets: \(manifest.targets.map(\.slug).joined(separator: ", ")))"
                    : ""
                return LCAgentToolExecutionOutcome(
                    content: "No matching headers in dump '\(dumpId)' target '\(resolvedSlug)' (total=\(allHeaders.count))\(targetNote)."
                )
            }

            let page = offset < filtered.count ? Array(filtered[offset..<min(filtered.count, offset + limit)]) : []
            var lines: [String] = [
                "Headers for dump '\(dumpId)' target '\(resolvedSlug)' (showing \(page.count) of \(filtered.count) matched, total=\(allHeaders.count), offset=\(offset)):"
            ]
            if manifest.targets.count > 1 {
                lines.append("Available target slugs: \(manifest.targets.map(\.slug).joined(separator: ", "))")
            }
            for item in page {
                let addr = item.vmAddress.map { " @ \($0)" } ?? ""
                let sub = item.subtitle.isEmpty ? "" : " | \(item.subtitle)"
                lines.append("- [\(item.kind)] \(item.name)\(addr)\(sub) | \(item.relativePath)")
            }
            if offset + page.count < filtered.count {
                lines.append("… (\(filtered.count - offset - page.count) more; pass offset=\(offset + page.count))")
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsPruneCaches(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("prune_caches")
        }
        let store = LCDumpStore.shared
        do {
            let freed = try await store.pruneCaches()
            return LCAgentToolExecutionOutcome(
                content: "Pruned binary dump caches and orphaned staging folders (freed \(formatBytes(freed)), dumps=\(store.entries.count))."
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsKeepLatest(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("keep_latest")
        }
        let count = args["count"]?.intValue ?? 1
        guard count >= 1 else {
            return errorOutcome("Parameter 'count' must be an integer >= 1.")
        }
        let bundleId = trimmedArg(args, "bundle_id")

        let store = LCDumpStore.shared
        do {
            if count == 1 && bundleId.isEmpty {
                let deleted = try await store.keepOnlyLatestPerBundle()
                return LCAgentToolExecutionOutcome(
                    content: "Kept latest dump per bundle. Deleted \(deleted) older dump(s); remaining=\(store.entries.count)."
                )
            }

            await store.reloadIndex()
            let matchingEntries: [LCDumpIndexEntry]
            if bundleId.isEmpty {
                matchingEntries = store.entries
            } else {
                matchingEntries = store.entries.filter {
                    $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame
                }
            }

            var grouped: [String: [LCDumpIndexEntry]] = [:]
            for entry in matchingEntries {
                let key = entry.bundleIdentifier.isEmpty
                    ? entry.displayName.lowercased()
                    : entry.bundleIdentifier.lowercased()
                grouped[key, default: []].append(entry)
            }

            var toDelete: [LCDumpIndexEntry] = []
            for group in grouped.values {
                let sorted = group.sorted {
                    if $0.createdAt != $1.createdAt {
                        return $0.createdAt > $1.createdAt
                    }
                    return $0.dumpId > $1.dumpId
                }
                if sorted.count > count {
                    toDelete.append(contentsOf: sorted.dropFirst(count))
                }
            }

            var deleted = 0
            for stale in toDelete {
                try Task.checkCancellation()
                try await store.deleteDump(dumpId: stale.dumpId)
                deleted += 1
            }
            let scope = bundleId.isEmpty ? "per bundle" : "for '\(bundleId)'"
            return LCAgentToolExecutionOutcome(
                content: "Kept latest \(count) dump(s) \(scope). Deleted \(deleted) older dump(s); remaining=\(store.entries.count)."
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsDeleteOlderThan(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("delete_older_than")
        }
        guard let days = args["days"]?.intValue, days >= 1 else {
            return errorOutcome("Missing or invalid required parameter 'days' (must be integer >= 1).")
        }
        let bundleId = trimmedArg(args, "bundle_id")

        let store = LCDumpStore.shared
        do {
            if bundleId.isEmpty {
                let deleted = try await store.deleteDumpsOlderThan(days: days)
                return LCAgentToolExecutionOutcome(
                    content: "Deleted \(deleted) dump(s) older than \(days) day(s); remaining=\(store.entries.count)."
                )
            }

            await store.reloadIndex()
            let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
            let stale = store.entries.filter {
                $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame && $0.createdAt < cutoff
            }
            var deleted = 0
            for entry in stale {
                try Task.checkCancellation()
                try await store.deleteDump(dumpId: entry.dumpId)
                deleted += 1
            }
            return LCAgentToolExecutionOutcome(
                content: "Deleted \(deleted) dump(s) for '\(bundleId)' older than \(days) day(s); remaining=\(store.entries.count)."
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsExportZip(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let dumpId = trimmedArg(args, "dump_id")
        guard isSafeSingleComponent(dumpId) else {
            return errorOutcome("Missing or invalid required parameter 'dump_id'.")
        }
        let excludeCaches = args["exclude_caches"]?.boolValue ?? true

        do {
            let zipURL = try await LCDumpStore.shared.exportDumpZip(dumpId: dumpId, excludeCaches: excludeCaches)
            let size = formatBytes(fileByteSize(at: zipURL))
            return LCAgentToolExecutionOutcome(
                content: "Exported dump '\(dumpId)' ZIP:\n- path: \(zipURL.path)\n- size: \(size)\n- exclude_caches: \(excludeCaches)"
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func dumpsCancel() -> LCAgentToolExecutionOutcome {
        let store = LCDumpStore.shared
        guard store.isDumping else {
            return LCAgentToolExecutionOutcome(content: "No binary dump is currently in progress.")
        }
        store.cancelActiveDump()
        return LCAgentToolExecutionOutcome(content: "Requested cancellation of the active binary dump.")
    }

    // MARK: - 3. debug_inspect

    private static let noDebugSessionOutcome = LCAgentToolExecutionOutcome(
        content: "No active Debug Studio session is open. Call open_app_debug_studio first.",
        isError: true
    )

    private static let notConnectedOutcome = LCAgentToolExecutionOutcome(
        content: "Debug Studio is open, but not yet connected to the guest Debug Agent.",
        isError: true
    )

    @MainActor
    private static func ensureDebugConnected(_ manager: LCDebugStudioManager) async -> Bool {
        if manager.isConnected {
            return true
        }
        if manager.isConnecting {
            return await manager.waitWhileConnecting(timeoutSeconds: 6.0)
        }
        return false
    }

    @MainActor
    private static func executeDebugInspect(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        if action == "close" {
            return debugClose()
        }

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionOutcome
        }

        switch action {
        case "ui_tree_rich":
            return await debugUITreeRich(manager: manager, args: args)
        case "object_inspect":
            return await debugObjectInspect(manager: manager, args: args)
        case "object_kvc":
            return await debugObjectKVC(manager: manager, args: args)
        case "heap_choose":
            return await debugHeapChoose(manager: manager, args: args)
        case "heap_snapshot":
            return await debugHeapSnapshot(manager: manager, args: args)
        case "heap_refs":
            return await debugHeapRefs(manager: manager, args: args)
        case "notifications_observers":
            return await debugNotificationObservers(manager: manager, args: args)
        case "db_list":
            return await debugDBList(manager: manager)
        case "db_query":
            return await debugDBQuery(manager: manager, args: args)
        case "fs_list":
            return await debugFSList(manager: manager, args: args)
        case "fs_read":
            return await debugFSRead(manager: manager, args: args)
        case "network_body":
            return await debugNetworkBody(manager: manager, args: args)
        case "replay_network":
            return await debugReplayNetwork(manager: manager, args: args)
        case "export_har":
            return await debugExportHAR(manager: manager, args: args)
        case "export_logs":
            return debugExportLogs(manager: manager, args: args)
        case "events":
            return await debugEvents(manager: manager, args: args)
        case "dylibs":
            return await debugDylibs(manager: manager, args: args)
        case "objc_search":
            return await debugObjCSearch(manager: manager, args: args)
        case "objc_inspect":
            return await debugObjCInspect(manager: manager, args: args)
        case "trace_start":
            return await debugTraceStart(manager: manager, args: args)
        case "trace_stop":
            return await debugTraceStop(manager: manager, args: args)
        case "trace_read":
            return await debugTraceRead(manager: manager, args: args)
        case "mempeek":
            return await debugMemPeek(manager: manager, args: args)
        case "runtime_diag":
            return await debugRuntimeDiagnostics(manager: manager, args: args)
        case "sandbox":
            return await debugSandbox(manager: manager, args: args)
        case "frida_info":
            return await debugFridaInfo(manager: manager)
        case "toggle_xray":
            return await debugToggleFlag(
                manager: manager,
                args: args,
                label: "UI X-Ray",
                read: { $0.telemetryStore.isXRayEnabled },
                toggle: { await $0.toggleXRay() }
            )
        case "toggle_tap_inspect":
            return await debugToggleFlag(
                manager: manager,
                args: args,
                label: "Tap Inspect",
                read: { $0.telemetryStore.isTapInspectEnabled },
                toggle: { await $0.toggleTapInspect() }
            )
        case "toggle_notifications":
            return await debugToggleFlag(
                manager: manager,
                args: args,
                label: "Notification Monitor",
                read: { $0.telemetryStore.isNotificationMonitorEnabled },
                toggle: { await $0.toggleNotificationMonitor() }
            )
        case "memory_warning":
            return await debugMemoryWarning(manager: manager)
        case "clear":
            return await debugClear(manager: manager, args: args)
        case "network_settings":
            return await debugNetworkSettings(manager: manager, args: args)
        case "set_mac_lan":
            return await debugSetMacLAN(manager: manager, args: args)
        case "attach_jit":
            return await debugAttachJIT(manager: manager)
        default:
            return errorOutcome("Unknown debug_inspect action '\(action)'.")
        }
    }

    @MainActor
    private static func resolveNetworkTransaction(
        idQuery: String,
        in manager: LCDebugStudioManager
    ) -> Resolution<LCDebugNetworkEntry> {
        let all = manager.networkStore.transactions
        func recentSample() -> String {
            let sample = all.prefix(15).map { tx in
                let dur = LCDebugFormatting.formatDuration(tx.durationMs)
                return "- id=\(tx.id) | [\(tx.statusBadgeText)] \(tx.method) \(tx.url) (\(dur))"
            }
            if sample.isEmpty {
                return "No network transactions have been captured yet."
            }
            return "Recent transactions (newest first):\n" + sample.joined(separator: "\n")
        }

        guard !idQuery.isEmpty else {
            return .failure(scrubbedCappedOutcome(
                "Missing required parameter 'request_id'.\n\(recentSample())",
                isError: true
            ))
        }
        if let exact = all.first(where: { $0.id == idQuery }) {
            return .resolved(exact)
        }
        let ciExact = all.filter { $0.id.caseInsensitiveCompare(idQuery) == .orderedSame }
        if ciExact.count == 1 {
            return .resolved(ciExact[0])
        }
        let lower = idQuery.lowercased()
        let prefixMatches = all.filter { $0.id.lowercased().hasPrefix(lower) }
        if prefixMatches.count == 1 {
            return .resolved(prefixMatches[0])
        }
        if prefixMatches.count > 1 {
            let list = prefixMatches.prefix(10).map { "- id=\($0.id) | \($0.method) \($0.url)" }.joined(separator: "\n")
            return .failure(scrubbedCappedOutcome(
                "Ambiguous request_id prefix '\(idQuery)' matched \(prefixMatches.count) transactions:\n\(list)",
                isError: true
            ))
        }
        return .failure(scrubbedCappedOutcome(
            "Network transaction '\(idQuery)' not found.\n\(recentSample())",
            isError: true
        ))
    }

    @MainActor
    private static func debugNetworkBody(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }

        let requestId = trimmedArg(args, "request_id")
        let entry: LCDebugNetworkEntry
        switch resolveNetworkTransaction(idQuery: requestId, in: manager) {
        case .resolved(let tx): entry = tx
        case .failure(let err): return err
        }

        let part = trimmedArg(args, "part").lowercased()
        let includeRequest: Bool
        let includeResponse: Bool
        switch part {
        case "", "both":
            includeRequest = true
            includeResponse = true
        case "request":
            includeRequest = true
            includeResponse = false
        case "response":
            includeRequest = false
            includeResponse = true
        default:
            return errorOutcome("Invalid part '\(part)'. Allowed: both, request, response.")
        }

        let redact = args["redact"]?.boolValue ?? true
        let maxBytes = min(max(256, args["max_bytes"]?.intValue ?? defaultNetworkBodyBytes), maxNetworkBodyBytes)

        var reqPayload: LCDebugNetworkBodyPayload?
        var respPayload: LCDebugNetworkBodyPayload?
        if includeRequest && includeResponse {
            async let reqFetch = manager.fetchNetworkBody(id: entry.id, part: "request", redact: redact)
            async let respFetch = manager.fetchNetworkBody(id: entry.id, part: "response", redact: redact)
            reqPayload = await reqFetch
            respPayload = await respFetch
        } else if includeRequest {
            reqPayload = await manager.fetchNetworkBody(id: entry.id, part: "request", redact: redact)
        } else {
            respPayload = await manager.fetchNetworkBody(id: entry.id, part: "response", redact: redact)
        }

        var lines: [String] = [
            "Network Transaction: \(entry.id)",
            "- \(entry.method) \(entry.url)",
            "- status: \(entry.statusBadgeText) | duration: \(LCDebugFormatting.formatDuration(entry.durationMs)) | size: \(LCDebugFormatting.formatByteCount(entry.effectiveByteCount)) | source: \(entry.displaySource) | mime: \(entry.mimeType.isEmpty ? "-" : entry.mimeType)",
            "- redacted: \(redact)"
        ]
        if !entry.error.isEmpty {
            lines.append("- error: \(entry.error)")
        }

        let perBodyBudget = (includeRequest && includeResponse) ? max(256, maxBytes / 2) : maxBytes

        if includeRequest {
            let headers = reqPayload?.requestHeaders ?? entry.requestHeaders
            lines.append("")
            lines.append("Request Headers (\(headers.count)):")
            appendFormattedHeaders(headers, redact: redact, into: &lines)
            lines.append("")
            let byteCount = reqPayload?.byteCount ?? entry.requestBytes ?? 0
            lines.append("Request Body (\(LCDebugFormatting.formatByteCount(byteCount))):")
            lines.append(formatBodyPayload(reqPayload, fallbackPreview: entry.requestBodyPreview, budgetBytes: perBodyBudget))
        }

        if includeResponse {
            let headers = respPayload?.responseHeaders ?? entry.responseHeaders
            lines.append("")
            lines.append("Response Headers (\(headers.count)):")
            appendFormattedHeaders(headers, redact: redact, into: &lines)
            lines.append("")
            let byteCount = respPayload?.byteCount ?? entry.responseBytes ?? entry.bytes
            lines.append("Response Body (\(LCDebugFormatting.formatByteCount(byteCount))):")
            lines.append(formatBodyPayload(respPayload, fallbackPreview: entry.responseBodyPreview, budgetBytes: perBodyBudget))
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"), maxBytes: maxBytes)
    }

    private static func appendFormattedHeaders(_ headers: [String: String], redact: Bool, into lines: inout [String]) {
        if headers.isEmpty {
            lines.append("  (none)")
            return
        }
        for pair in LCDebugFormatting.sortedHeaderPairs(headers) {
            let displayValue = (redact && sensitiveHeaderNames.contains(pair.key.lowercased()))
                ? "[REDACTED]"
                : pair.value
            lines.append("  \(pair.key): \(displayValue)")
        }
    }

    private static func formatBodyPayload(
        _ payload: LCDebugNetworkBodyPayload?,
        fallbackPreview: String,
        budgetBytes: Int
    ) -> String {
        guard let payload else {
            return fallbackPreview.isEmpty ? "(empty)" : truncateUTF8Bytes(fallbackPreview, maxBytes: budgetBytes)
        }
        if payload.isBinary || payload.isImage {
            var summary = "[\(payload.isImage ? "image" : "binary") payload, \(payload.byteCount) bytes, mime=\(payload.mimeType.isEmpty ? "unknown" : payload.mimeType)]"
            if !payload.hexPreview.isEmpty {
                summary += "\nHex preview:\n" + truncateUTF8Bytes(payload.hexPreview, maxBytes: min(2048, budgetBytes))
            }
            return summary
        }
        let body = payload.text.isEmpty ? fallbackPreview : payload.text
        if body.isEmpty {
            return "(empty)"
        }
        var formatted = truncateUTF8Bytes(body, maxBytes: budgetBytes)
        if payload.truncated && !formatted.contains("truncated") {
            formatted += "\n… [truncated by Debug Agent]"
        }
        return formatted
    }

    @MainActor
    private static func debugReplayNetwork(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }

        let requestId = trimmedArg(args, "request_id")
        let entry: LCDebugNetworkEntry
        switch resolveNetworkTransaction(idQuery: requestId, in: manager) {
        case .resolved(let tx): entry = tx
        case .failure(let err): return err
        }

        var requestBody = entry.requestBodyPreview
        if entry.hasRequestBody == true,
           let full = await manager.fetchNetworkBody(id: entry.id, part: "request", redact: false),
           !full.text.isEmpty {
            requestBody = full.text
        }

        let target = LCDebugNetworkReplayTarget(
            id: UUID().uuidString,
            transactionId: entry.id,
            method: entry.method,
            url: entry.url,
            headers: entry.requestHeaders,
            body: requestBody
        )
        let result = await manager.replayTransaction(target)
        var lines: [String] = [
            "Replayed network request '\(entry.id)' (\(entry.method) \(entry.url)):",
            "- ok: \(result.ok)"
        ]
        if let code = result.statusCode { lines.append("- status_code: \(code)") }
        if let dur = result.durationMs { lines.append("- duration_ms: \(dur)") }
        if let bytes = result.bytes { lines.append("- bytes: \(bytes)") }
        if let err = result.error, !err.isEmpty { lines.append("- error: \(err)") }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"), isError: !result.ok)
    }

    @MainActor
    private static func debugExportHAR(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let redact = args["redact"]?.boolValue ?? true
        guard let url = await manager.exportHARFileURL(redact: redact) else {
            return errorOutcome("Failed to export HAR from Debug Agent.")
        }
        let size = formatBytes(fileByteSize(at: url))
        return LCAgentToolExecutionOutcome(
            content: "Exported HAR archive:\n- path: \(url.path)\n- size: \(size)\n- redacted: \(redact)"
        )
    }

    @MainActor
    private static func debugExportLogs(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) -> LCAgentToolExecutionOutcome {
        let level = trimmedArg(args, "level").lowercased()
        let allowedLevels: Set<String> = ["", "all", "error", "warning", "info", "debug", "fault"]
        guard allowedLevels.contains(level) else {
            return errorOutcome("Invalid level '\(level)'. Allowed: all, error, warning, info, debug, fault.")
        }

        if level.isEmpty || level == "all" {
            guard let url = manager.exportLogsFileURL() else {
                return errorOutcome("Failed to write console logs export file.")
            }
            let size = formatBytes(fileByteSize(at: url))
            return LCAgentToolExecutionOutcome(
                content: "Exported console logs:\n- path: \(url.path)\n- lines: \(manager.consoleStore.filteredLogs.count) (total_buffered: \(manager.consoleStore.totalCount))\n- size: \(size)"
            )
        }

        let filtered = manager.consoleStore.logs.filter { entry in
            if level == "error" {
                return entry.isErrorLike
            }
            return entry.effectiveLevel.lowercased() == level
        }
        let rawContent = filtered.map { entry in
            let stamp = LCDebugFormatting.formatTimestamp(entry.timestamp)
            let sub = (entry.subsystem?.isEmpty == false) ? ":\(entry.subsystem!)" : ""
            return "\(stamp.isEmpty ? "" : "[\(stamp)] ")[\(entry.stream.uppercased())\(sub)] \(entry.text)"
        }.joined(separator: "\n")
        let scrubbed = LCAgentKeychain.scrubSecrets(from: rawContent)

        do {
            let outURL = try lcExportArtifactFileURL(
                fileName: "LiveContainer-Logs-\(level)-\(Int(Date().timeIntervalSince1970)).log"
            )
            try scrubbed.write(to: outURL, atomically: true, encoding: .utf8)
            let size = formatBytes(fileByteSize(at: outURL))
            return LCAgentToolExecutionOutcome(
                content: "Exported filtered console logs (level=\(level)):\n- path: \(outURL.path)\n- lines: \(filtered.count)\n- size: \(size)"
            )
        } catch {
            return errorOutcome("Failed to write filtered logs file: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugEvents(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        if await ensureDebugConnected(manager) {
            await manager.loadEvents()
        }
        let kind = trimmedArg(args, "kind").lowercased()
        let query = trimmedArg(args, "query")
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 200)

        let all = manager.inspectorStore.uiEvents
        let filtered = all.filter { ev in
            if !kind.isEmpty && kind != "all" && ev.kind.lowercased() != kind {
                return false
            }
            guard !query.isEmpty else { return true }
            return ev.title.localizedCaseInsensitiveContains(query)
                || ev.detail.localizedCaseInsensitiveContains(query)
                || ev.kind.localizedCaseInsensitiveContains(query)
                || ev.viewController.localizedCaseInsensitiveContains(query)
                || ev.target.localizedCaseInsensitiveContains(query)
        }

        let slice = Array(filtered.prefix(limit))
        if slice.isEmpty {
            return LCAgentToolExecutionOutcome(content: "No matching debug UI events (total buffered: \(all.count)).")
        }

        var lines: [String] = ["Debug UI Events (showing \(slice.count) of \(filtered.count), newest first, total=\(all.count)):"]
        for ev in slice {
            let ts = LCDebugFormatting.formatTimestamp(ev.timestamp)
            let tsPrefix = ts.isEmpty ? "" : "[\(ts)] "
            var row = "- \(tsPrefix)[\(ev.kind.uppercased())] \(ev.title)"
            if !ev.detail.isEmpty { row += " — \(ev.detail)" }
            if !ev.viewController.isEmpty { row += " | vc=\(ev.viewController)" }
            if !ev.target.isEmpty { row += " | target=\(ev.target)" }
            lines.append(row)
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugDylibs(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }

        let filter = trimmedArg(args, "filter")
        let includeSystem = args["include_system"]?.boolValue ?? !filter.isEmpty
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)

        if let richAll = try? await manager.fetchDylibsRich() {
            let filtered = richAll.filter { img in
                if !includeSystem && img.isSystem { return false }
                guard !filter.isEmpty else { return true }
                return img.name.localizedCaseInsensitiveContains(filter)
                    || img.path.localizedCaseInsensitiveContains(filter)
                    || (img.uuid?.localizedCaseInsensitiveContains(filter) ?? false)
            }
            let slice = Array(filtered.prefix(limit))
            let systemCount = richAll.reduce(into: 0) { if $1.isSystem { $0 += 1 } }
            var lines: [String] = [
                "Loaded Dylibs/Images (showing \(slice.count) of \(filtered.count) matched; total=\(richAll.count), app=\(richAll.count - systemCount), system=\(systemCount), include_system=\(includeSystem)):"
            ]
            if slice.isEmpty {
                lines.append("(none matched)")
            } else {
                for img in slice {
                    let slidePart = (img.slide?.isEmpty == false) ? " slide=\(img.slide!)" : ""
                    let uuidPart = (img.uuid?.isEmpty == false) ? " uuid=\(img.uuid!)" : ""
                    lines.append("- [\(img.index)] \(img.name) @ \(img.base)\(slidePart)\(uuidPart) | \(img.path) [\(img.isSystem ? "system" : "app")]")
                }
                if filtered.count > slice.count {
                    lines.append("… (\(filtered.count - slice.count) more omitted)")
                }
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        }

        await manager.loadDylibs()
        let all = manager.inspectorStore.dylibs
        let filtered = all.filter { img in
            if !includeSystem && img.isSystem { return false }
            guard !filter.isEmpty else { return true }
            return img.name.localizedCaseInsensitiveContains(filter)
                || img.path.localizedCaseInsensitiveContains(filter)
        }

        let slice = Array(filtered.prefix(limit))
        let systemCount = all.reduce(into: 0) { if $1.isSystem { $0 += 1 } }
        var lines: [String] = [
            "Loaded Dylibs/Images (showing \(slice.count) of \(filtered.count) matched; total=\(all.count), app=\(all.count - systemCount), system=\(systemCount), include_system=\(includeSystem)):"
        ]
        if slice.isEmpty {
            lines.append("(none matched)")
        } else {
            for img in slice {
                lines.append("- [\(img.index)] \(img.name) @ \(img.base) | \(img.path) [\(img.isSystem ? "system" : "app")]")
            }
            if filtered.count > slice.count {
                lines.append("… (\(filtered.count - slice.count) more omitted)")
            }
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugObjCSearch(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let query = trimmedArg(args, "query")
        let imageFilter = trimmedArg(args, "image")
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)

        let matches = await manager.searchObjCClasses(
            query: query,
            image: imageFilter.isEmpty ? nil : imageFilter,
            limit: limit
        )
        let slice = Array(matches.prefix(limit))

        let imageNote = imageFilter.isEmpty ? "" : ", image='\(imageFilter)'"
        var lines: [String] = ["ObjC classes matching '\(query)'\(imageNote) (showing \(slice.count) of \(matches.count)):"]
        if slice.isEmpty {
            lines.append("(none)")
        } else {
            lines.append(contentsOf: slice.map { "- \($0)" })
            if matches.count > slice.count {
                lines.append("… (\(matches.count - slice.count) more omitted)")
            }
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugObjCInspect(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let className = trimmedArg(args, "class_name")
        guard !className.isEmpty else {
            return errorOutcome("Missing required parameter 'class_name' for objc_inspect.")
        }

        if let rich = try? await manager.fetchObjCClassDetailRich(className) {
            if let err = rich.error, !err.isEmpty {
                return errorOutcome("ObjC class '\(className)': \(err)")
            }
            let resolvedName = (rich.className?.isEmpty == false) ? rich.className! : className
            let superName = (rich.superclassName?.isEmpty == false) ? rich.superclassName! : "(none)"
            var lines: [String] = [
                "ObjC Class: \(resolvedName)",
                "- superclass: \(superName)"
            ]
            if let img = rich.image, !img.isEmpty {
                lines.append("- image: \(img)")
            }
            if let sz = rich.instanceSize {
                lines.append("- instance_size: \(sz) bytes")
            }
            if let protos = rich.protocols, !protos.isEmpty {
                lines.append("- protocols (\(protos.count)): \(protos.joined(separator: ", "))")
            }

            if let propDetails = rich.propertyDetails, !propDetails.isEmpty {
                lines.append("- properties (\(propDetails.count)):")
                for p in propDetails.prefix(150) {
                    let attrs = (p.attributes?.isEmpty == false) ? " [\(p.attributes!)]" : ""
                    lines.append("  - \(p.name)\(attrs)")
                }
            } else if let props = rich.properties {
                lines.append("- properties (\(props.count)):")
                lines.append(contentsOf: props.prefix(150).map { "  - \($0)" })
            }

            if let ivarDetails = rich.ivarDetails, !ivarDetails.isEmpty {
                lines.append("- ivars (\(ivarDetails.count)):")
                for iv in ivarDetails.prefix(150) {
                    let enc = (iv.typeEncoding?.isEmpty == false) ? " (\(iv.typeEncoding!))" : ""
                    let off = (iv.offsetHex?.isEmpty == false) ? " @ \(iv.offsetHex!)" : ""
                    lines.append("  - \(iv.name)\(enc)\(off)")
                }
            } else if let ivars = rich.ivars {
                lines.append("- ivars (\(ivars.count)):")
                lines.append(contentsOf: ivars.prefix(150).map { "  - \($0)" })
            }

            let cMethods = rich.classMethods ?? []
            if !cMethods.isEmpty {
                lines.append("- class methods + (\(cMethods.count)):")
                for m in cMethods.prefix(150) {
                    lines.append("  - \(formatMethodDetailLine(m, defaultPrefix: "+"))")
                }
            }

            let iMethods = rich.instanceMethods ?? []
            if !iMethods.isEmpty {
                lines.append("- instance methods - (\(iMethods.count)):")
                for m in iMethods.prefix(200) {
                    lines.append("  - \(formatMethodDetailLine(m, defaultPrefix: "-"))")
                }
            } else if cMethods.isEmpty, let methods = rich.methods {
                lines.append("- methods (\(methods.count)):")
                lines.append(contentsOf: methods.prefix(250).map { "  - \($0)" })
            }

            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        }

        guard let detail = await manager.inspectObjCClass(className),
              !(detail.className.isEmpty && detail.methods.isEmpty && detail.properties.isEmpty && detail.ivars.isEmpty) else {
            return errorOutcome("ObjC class '\(className)' was not found or could not be inspected.")
        }

        var lines: [String] = [
            "ObjC Class: \(detail.className.isEmpty ? className : detail.className)",
            "- superclass: \(detail.superclassName.isEmpty ? "(none)" : detail.superclassName)"
        ]
        if !detail.image.isEmpty {
            lines.append("- image: \(detail.image)")
        }
        lines.append("- properties (\(detail.properties.count)):")
        lines.append(contentsOf: detail.properties.prefix(200).map { "  - \($0)" })
        lines.append("- ivars (\(detail.ivars.count)):")
        lines.append(contentsOf: detail.ivars.prefix(200).map { "  - \($0)" })
        lines.append("- methods (\(detail.methods.count)):")
        lines.append(contentsOf: detail.methods.prefix(300).map { "  - \($0)" })
        if detail.methods.count > 300 {
            lines.append("  … (\(detail.methods.count - 300) more methods omitted)")
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    private static func formatMethodDetailLine(_ m: LCDebugMethodDetail, defaultPrefix: String) -> String {
        let sig = (m.signature?.isEmpty == false) ? m.signature! : "\(defaultPrefix)\(m.selector)"
        var parts: [String] = [sig]
        if let enc = m.typeEncoding, !enc.isEmpty {
            parts.append("enc=\(enc)")
        }
        if let imp = m.imp, !imp.isEmpty {
            parts.append("imp=\(imp)")
        }
        if let img = m.image, !img.isEmpty {
            let shortImg = URL(fileURLWithPath: img).lastPathComponent
            let offPart = (m.offset?.isEmpty == false) ? "+\(m.offset!)" : ""
            parts.append("\(shortImg)\(offPart)")
        }
        return parts.joined(separator: " | ")
    }

    @MainActor
    private static func debugTraceStart(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let className = trimmedArg(args, "class_name")
        let selector = trimmedArg(args, "selector")
        guard !className.isEmpty, !selector.isEmpty else {
            return errorOutcome("Missing required parameters 'class_name' and 'selector' for trace_start.")
        }

        do {
            let res = try await manager.startMethodTrace(className: className, selectorName: selector)
            if !res.ok {
                return errorOutcome("Failed to start method trace on \(className).\(selector): \(res.error ?? "unknown error")")
            }
            var lines: [String] = []
            if let hook = res.trace {
                lines.append("Started JIT-less read-only method trace: \(hook.signature)")
                lines.append("- type_encoding: \(hook.typeEncoding)")
                lines.append("- hit_count: \(hook.hitCount)")
            } else {
                lines.append("Started JIT-less read-only method trace on \(className) \(selector).")
            }
            let activeCount = res.activeTraces?.count ?? 0
            lines.append("- active_traces (\(activeCount)/16): \((res.activeTraces ?? []).map(\.signature).joined(separator: ", "))")
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to start method trace: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugTraceStop(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let className = trimmedArg(args, "class_name")
        let selector = trimmedArg(args, "selector")
        if (!className.isEmpty && selector.isEmpty) || (className.isEmpty && !selector.isEmpty) {
            return errorOutcome("Provide both 'class_name' and 'selector' to stop one trace, or omit both to stop all active traces.")
        }

        do {
            let res = try await manager.stopMethodTrace(
                className: className.isEmpty ? nil : className,
                selectorName: selector.isEmpty ? nil : selector
            )
            let stopped = res.stopped ?? 0
            let remaining = res.activeTraces ?? []
            let scope = className.isEmpty ? "all traces" : "\(className) \(selector)"
            let lines: [String] = [
                "Stopped \(stopped) method trace hook(s) for \(scope).",
                "- remaining_active_traces (\(remaining.count)): \(remaining.isEmpty ? "(none)" : remaining.map(\.signature).joined(separator: ", "))"
            ]
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to stop method trace: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugTraceRead(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let query = trimmedArg(args, "query")
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 250)

        do {
            let snap = try await manager.fetchTraceSnapshot()
            let active = snap.activeTraces ?? []
            let allEvents = snap.events ?? []
            let filtered = allEvents.filter { ev in
                guard !query.isEmpty else { return true }
                return ev.signature.localizedCaseInsensitiveContains(query)
                    || ev.className.localizedCaseInsensitiveContains(query)
                    || ev.selector.localizedCaseInsensitiveContains(query)
                    || ev.returnValue.localizedCaseInsensitiveContains(query)
                    || ev.args.contains(where: { $0.localizedCaseInsensitiveContains(query) })
            }
            let recent = Array(filtered.suffix(limit).reversed())

            var lines: [String] = [
                "ObjC Method Tracer Snapshot (active_hooks=\(active.count), total_events=\(allEvents.count), showing=\(recent.count)):"
            ]
            if active.isEmpty {
                lines.append("Active Hooks: (none)")
            } else {
                lines.append("Active Hooks:")
                for hook in active {
                    lines.append("- \(hook.signature) | hits=\(hook.hitCount) | enc=\(hook.typeEncoding)")
                }
            }
            lines.append("")
            if recent.isEmpty {
                lines.append("Trace Events: (none matched)")
            } else {
                lines.append("Recent Trace Events (newest first):")
                for ev in recent {
                    let ts = LCDebugFormatting.formatTimestamp(ev.timestamp)
                    let tsPrefix = ts.isEmpty ? "" : "[\(ts)] "
                    let argsText = ev.args.isEmpty ? "" : " args=[\(ev.args.joined(separator: ", "))]"
                    let durText = String(format: "%.3fms", ev.durationMs)
                    lines.append("- \(tsPrefix)[\(ev.thread)] \(ev.signature)\(argsText) -> \(ev.returnValue) (\(durText))")
                    if !ev.backtrace.isEmpty {
                        for frame in ev.backtrace.prefix(3) {
                            lines.append("    \(frame)")
                        }
                    }
                }
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to read trace events: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugMemPeek(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let addrArg = trimmedArg(args, "address")
        let imageArg = trimmedArg(args, "image")
        let offsetArg = trimmedArg(args, "unslid_offset")
        let length = min(max(1, args["length"]?.intValue ?? 64), 4096)

        guard !addrArg.isEmpty || !imageArg.isEmpty else {
            return errorOutcome("Provide either 'address' (hex/decimal) or 'image' (with optional 'unslid_offset') for mempeek.")
        }

        do {
            let res = try await manager.peekMemory(
                address: addrArg.isEmpty ? nil : addrArg,
                image: imageArg.isEmpty ? nil : imageArg,
                unslidOffset: offsetArg.isEmpty ? nil : offsetArg,
                length: length
            )
            guard res.ok else {
                return errorOutcome("Memory peek failed: \(res.error ?? "unreadable address")")
            }
            var lines: [String] = [
                "Read-Only Memory Peek:",
                "- address: \(res.address ?? "?") | bytes_read: \(res.bytesRead ?? 0)/\(res.length ?? length)"
            ]
            if let slide = res.slide, !slide.isEmpty {
                lines.append("- aslr_slide: \(slide)")
            }
            if let img = res.image, !img.isEmpty {
                let offPart = (res.imageOffset?.isEmpty == false) ? " +\(res.imageOffset!)" : ""
                let basePart = (res.imageBase?.isEmpty == false) ? " (base=\(res.imageBase!))" : ""
                lines.append("- image: \(img)\(offPart)\(basePart)")
            }
            if let sym = res.symbol, !sym.isEmpty {
                let offPart = (res.symbolOffset?.isEmpty == false) ? " +\(res.symbolOffset!)" : ""
                lines.append("- symbol: \(sym)\(offPart)")
            }
            if let dump = res.hexdump, !dump.isEmpty {
                lines.append("")
                lines.append(dump)
            } else if let hex = res.hex, !hex.isEmpty {
                lines.append("- hex: \(hex)")
                if let ascii = res.ascii, !ascii.isEmpty {
                    lines.append("- ascii: \(ascii)")
                }
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Memory peek failed: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugRuntimeDiagnostics(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let redact = args["redact"]?.boolValue ?? true
        let section = trimmedArg(args, "section").lowercased()
        let allowedSections: Set<String> = ["", "all", "keychain", "cookies", "cache", "pasteboard", "bundle", "process"]
        guard allowedSections.contains(section) else {
            return errorOutcome("Invalid section '\(section)' for runtime_diag. Allowed: all, keychain, cookies, cache, pasteboard, bundle, process.")
        }
        let limit = min(max(1, args["limit"]?.intValue ?? 80), 200)

        do {
            let diag = try await manager.fetchRuntimeDiagnostics(redact: redact)
            let showAll = section.isEmpty || section == "all"
            var lines: [String] = [
                "Runtime Diagnostics (redacted=\(diag.redacted ?? redact), home=\(diag.sandboxHome ?? ""), userDefaultsKeys=\(diag.userDefaultsCount ?? 0)):"
            ]

            if showAll || section == "process", let p = diag.processInfo {
                lines.append("")
                lines.append("Process Info:")
                lines.append("- name: \(p.processName ?? "?") | pid: \(p.processIdentifier.map(String.init) ?? "?")")
                lines.append("- os: \(p.operatingSystemVersionString ?? "?")")
                lines.append("- thermal: \(p.thermalState ?? "?") | low_power: \(p.lowPowerModeEnabled.map(String.init) ?? "?")")
                if let memMB = p.physicalMemoryMB {
                    lines.append("- physical_memory: \(String(format: "%.1f MB", memMB)) | active_cpus: \(p.activeProcessorCount ?? 0)/\(p.processorCount ?? 0)")
                }
            }

            if showAll || section == "bundle", let b = diag.bundleInfo {
                lines.append("")
                lines.append("Bundle Info:")
                lines.append("- bundle_id: \(b.bundleIdentifier ?? "") | name: \(b.displayName?.isEmpty == false ? b.displayName! : (b.bundleName ?? ""))")
                lines.append("- version: \(b.shortVersion ?? "") (\(b.bundleVersion ?? "")) | min_os: \(b.minimumOSVersion ?? "") | sdk: \(b.sdkName ?? "")")
                if let schemes = b.urlSchemes, !schemes.isEmpty {
                    lines.append("- url_schemes: \(schemes.joined(separator: ", "))")
                }
                if let total = b.totalKeyCount {
                    lines.append("- info_plist_keys (\(total)): \((b.keys ?? []).prefix(40).joined(separator: ", "))")
                }
            }

            if showAll || section == "keychain" {
                let items = diag.keychainItems ?? []
                let countsDesc = (diag.keychainCountsByClass ?? [:]).keys.sorted().map { k in
                    "\(k)=\(diag.keychainCountsByClass?[k] ?? 0)"
                }.joined(separator: ", ")
                lines.append("")
                lines.append("Keychain (all 5 classes; \(countsDesc.isEmpty ? "empty" : countsDesc); showing \(min(items.count, limit)) of \(items.count)):")
                if items.isEmpty {
                    lines.append("  (none)")
                } else {
                    for item in items.prefix(limit) {
                        var parts: [String] = ["[\(item.secClass ?? "item")]"]
                        if let svc = item.service, !svc.isEmpty { parts.append("service=\(svc)") }
                        if let acct = item.account, !acct.isEmpty { parts.append("account=\(acct)") }
                        if let lbl = item.label, !lbl.isEmpty { parts.append("label=\(lbl)") }
                        if let acc = item.accessible, !acc.isEmpty { parts.append("accessible=\(acc)") }
                        if let sync = item.synchronizable, sync { parts.append("sync=true") }
                        if let created = item.creationDate, !created.isEmpty { parts.append("created=\(created)") }
                        if let val = item.value, !val.isEmpty {
                            parts.append("value=\(redact ? "[REDACTED]" : val)")
                        }
                        lines.append("  - \(parts.joined(separator: " | "))")
                    }
                }
            }

            if showAll || section == "cookies" {
                let cookies = diag.cookies ?? []
                lines.append("")
                lines.append("HTTP Cookies (showing \(min(cookies.count, limit)) of \(cookies.count)):")
                if cookies.isEmpty {
                    lines.append("  (none)")
                } else {
                    for c in cookies.prefix(limit) {
                        let flags = "\(c.isSecure ? "Secure" : "Plain")/\(c.isHTTPOnly ? "HttpOnly" : "JS")"
                        let exp = (c.expiresDate?.isEmpty == false) ? " exp=\(c.expiresDate!)" : " session"
                        let valPart = redact ? "" : " val=\(c.value ?? "")"
                        lines.append("  - \(c.domain)\(c.path) \(c.name) [\(flags)]\(exp)\(valPart)")
                    }
                }
            }

            if showAll || section == "cache", let cache = diag.urlCache {
                lines.append("")
                lines.append("URLCache:")
                lines.append("- memory: \(formatBytes(cache.memoryUsage)) / \(formatBytes(cache.memoryCapacity))")
                lines.append("- disk: \(formatBytes(cache.diskUsage)) / \(formatBytes(cache.diskCapacity))")
            }

            if showAll || section == "pasteboard", let pb = diag.pasteboard {
                lines.append("")
                lines.append("Pasteboard Metadata (read-only metadata; content not accessed):")
                lines.append("- items: \(pb.numberOfItems) | hasStrings=\(pb.hasStrings) | hasURLs=\(pb.hasURLs) | hasImages=\(pb.hasImages)")
            }

            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to load runtime diagnostics: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugSandbox(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let pathFilter = trimmedArg(args, "path")
        let section = trimmedArg(args, "section").lowercased()
        let allowedSections: Set<String> = ["", "all", "files", "defaults", "keychain"]
        guard allowedSections.contains(section) else {
            return errorOutcome("Invalid section '\(section)'. Allowed: all, files, defaults, keychain.")
        }
        let limit = min(max(1, args["limit"]?.intValue ?? 150), 500)

        await manager.loadSandbox()
        guard let summary = manager.inspectorStore.sandboxSummary else {
            return errorOutcome("Failed to load sandbox snapshot from Debug Agent.")
        }

        let includeFiles = section.isEmpty || section == "all" || section == "files"
        let includeDefaults = section.isEmpty || section == "all" || section == "defaults"
        let includeKeychain = section.isEmpty || section == "all" || section == "keychain"

        var lines: [String] = [
            "Runtime Sandbox Snapshot (home=\(summary.home)):",
            "Note: /api/sandbox returns a top-level snapshot (Documents, Library/Preferences, Library/Caches, tmp); use app_list_files(scope: 'data') for arbitrary subdirectories."
        ]

        if includeFiles {
            let normalizedFilter = pathFilter.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let files = normalizedFilter.isEmpty
                ? summary.files
                : summary.files.filter { $0.path.localizedCaseInsensitiveContains(normalizedFilter) }
            lines.append("")
            lines.append("Files (showing \(min(files.count, limit)) of \(files.count), total=\(summary.files.count)):")
            if files.isEmpty {
                lines.append("  (none)")
            } else {
                for file in files.prefix(limit) {
                    lines.append("  - [\(file.type)] \(file.path) (\(formatBytes(file.size)))")
                }
            }
        }

        if includeDefaults {
            let keys = summary.sortedUserDefaultKeys
            lines.append("")
            lines.append("UserDefaults (showing \(min(keys.count, limit)) of \(keys.count)):")
            if keys.isEmpty {
                lines.append("  (none)")
            } else {
                for key in keys.prefix(limit) {
                    let val = summary.userDefaults[key] ?? ""
                    lines.append("  - \(key) = \(val)")
                }
            }
        }

        if includeKeychain {
            let items = summary.keychainItems
            lines.append("")
            lines.append("Keychain Items (metadata only; values redacted; showing \(min(items.count, limit)) of \(items.count)):")
            if items.isEmpty {
                lines.append("  (none)")
            } else {
                for item in items.prefix(limit) {
                    let byteLen = item.value.utf8.count
                    lines.append("  - service=\(item.service) | account=\(item.account) | group=\(item.accessGroup) | value=[REDACTED: \(byteLen) bytes]")
                }
            }
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugFridaInfo(manager: LCDebugStudioManager) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        await manager.loadFridaInfo()
        guard let info = manager.inspectorStore.fridaInfo else {
            return errorOutcome("Failed to load Frida/LLDB info from Debug Agent.")
        }

        let lines: [String] = [
            "Frida / LLDB Attach Info:",
            "- pid: \(info.pid)",
            "- bundle_id: \(info.bundleId)",
            "- executable_path: \(info.executablePath)",
            "- bundle_path: \(info.bundlePath)",
            "- is_jit: \(info.isJIT)",
            "- frida_gadget_loaded: \(info.fridaGadgetLoaded)",
            "- native_agent_active: \(info.nativeAgentActive.map(String.init) ?? "unknown")",
            "- frida_attach_cmd: \(info.fridaAttachCmd)",
            "- lldb_cmd: \(info.lldbCmd)",
            "- tip: \(info.fridaGadgetTip)"
        ]
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugToggleFlag(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue],
        label: String,
        read: @MainActor (LCDebugStudioManager) -> Bool,
        toggle: @MainActor (LCDebugStudioManager) async -> Void
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        await manager.refreshStatusOnly()
        let current = read(manager)
        if let desired = args["enabled"]?.boolValue, current == desired {
            return LCAgentToolExecutionOutcome(
                content: "\(label) was already \(desired ? "enabled" : "disabled")."
            )
        }
        await toggle(manager)
        let after = read(manager)
        return LCAgentToolExecutionOutcome(
            content: "\(label) is now \(after ? "enabled" : "disabled")."
        )
    }

    @MainActor
    private static func debugMemoryWarning(manager: LCDebugStudioManager) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        await manager.simulateMemoryWarning()
        return LCAgentToolExecutionOutcome(content: "Sent simulated memory warning to the guest app.")
    }

    @MainActor
    private static func debugClear(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("clear")
        }
        let target = trimmedArg(args, "target").lowercased()
        switch target {
        case "logs":
            await manager.clearLogs()
            return LCAgentToolExecutionOutcome(content: "Cleared Debug Studio console logs.")
        case "network":
            await manager.clearNetwork(filteredOnly: false)
            return LCAgentToolExecutionOutcome(content: "Cleared Debug Studio network transactions.")
        case "events":
            await manager.clearUIEvents()
            return LCAgentToolExecutionOutcome(content: "Cleared Debug Studio UI events.")
        case "all":
            await manager.clearLogs()
            await manager.clearNetwork(filteredOnly: false)
            await manager.clearUIEvents()
            return LCAgentToolExecutionOutcome(content: "Cleared Debug Studio logs, network transactions, and UI events.")
        default:
            return errorOutcome("Missing or invalid 'target' for clear. Allowed: logs, network, events, all.")
        }
    }

    @MainActor
    private static func debugNetworkSettings(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        await manager.loadNetworkSettings()

        if let patch = args["network_settings"]?.objectValue, !patch.isEmpty {
            var next = manager.networkStore.settings
            var shouldUpdateCore = false
            var shouldClearExcluded = false
            var hostToAdd: String?
            var hostToRemove: String?
            var errors: [String] = []

            for key in patch.keys.sorted() {
                let val = patch[key]!
                switch key {
                case "paused":
                    guard let b = val.boolValue else {
                        errors.append("paused: expected boolean.")
                        continue
                    }
                    next.paused = b
                    shouldUpdateCore = true
                case "cache_media_bodies":
                    guard let b = val.boolValue else {
                        errors.append("cache_media_bodies: expected boolean.")
                        continue
                    }
                    next.cacheMediaBodies = b
                    shouldUpdateCore = true
                case "cache_limit_mb":
                    guard let n = val.intValue, n >= 1 else {
                        errors.append("cache_limit_mb: expected integer >= 1.")
                        continue
                    }
                    next.cacheLimitMB = n
                    shouldUpdateCore = true
                case "max_transactions":
                    guard let n = val.intValue, n >= 10 else {
                        errors.append("max_transactions: expected integer >= 10.")
                        continue
                    }
                    next.maxTransactions = n
                    shouldUpdateCore = true
                case "redact_sensitive":
                    guard let b = val.boolValue else {
                        errors.append("redact_sensitive: expected boolean.")
                        continue
                    }
                    next.redactSensitive = b
                    shouldUpdateCore = true
                case "excluded_hosts":
                    guard let arr = val.arrayValue else {
                        errors.append("excluded_hosts: expected array of strings.")
                        continue
                    }
                    var hosts: [String] = []
                    for item in arr {
                        guard let rawHost = item.stringValue else {
                            errors.append("excluded_hosts: all items must be strings.")
                            break
                        }
                        let cleaned = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if !cleaned.isEmpty {
                            hosts.append(cleaned)
                        }
                    }
                    next.excludedHosts = hosts
                    shouldUpdateCore = true
                case "clear_excluded_hosts":
                    guard let b = val.boolValue else {
                        errors.append("clear_excluded_hosts: expected boolean.")
                        continue
                    }
                    shouldClearExcluded = b
                case "add_excluded_host":
                    guard let s = val.stringValue else {
                        errors.append("add_excluded_host: expected string.")
                        continue
                    }
                    let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { hostToAdd = cleaned }
                case "remove_excluded_host":
                    guard let s = val.stringValue else {
                        errors.append("remove_excluded_host: expected string.")
                        continue
                    }
                    let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { hostToRemove = cleaned }
                default:
                    errors.append("\(key): unknown network_settings key.")
                }
            }

            guard errors.isEmpty else {
                return errorOutcome("Invalid network_settings:\n- " + errors.joined(separator: "\n- "))
            }

            if shouldUpdateCore {
                await manager.updateNetworkSettings(next)
            }
            if shouldClearExcluded {
                await manager.clearExcludedHosts()
            }
            if let hostToAdd {
                await manager.excludeHost(hostToAdd)
            }
            if let hostToRemove {
                await manager.removeExcludedHost(hostToRemove)
            }
        }

        let cfg = manager.networkStore.settings
        let lines: [String] = [
            "Debug Network Capture Settings:",
            "- paused: \(cfg.paused)",
            "- cache_media_bodies: \(cfg.cacheMediaBodies)",
            "- cache_limit_mb: \(cfg.cacheLimitMB)",
            "- max_transactions: \(cfg.maxTransactions)",
            "- redact_sensitive: \(cfg.redactSensitive)",
            "- excluded_hosts (\(cfg.excludedHosts.count)): \(cfg.excludedHosts.isEmpty ? "[]" : cfg.excludedHosts.joined(separator: ", "))"
        ]
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugSetMacLAN(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        guard let enabled = args["enabled"]?.boolValue else {
            return errorOutcome("Missing required boolean parameter 'enabled' for set_mac_lan.")
        }

        await manager.setMacLAN(enabled: enabled)
        let t = manager.telemetryStore
        var lines: [String] = [
            "Mac LAN Debug Server: enabled=\(t.isMacLANEnabled)"
        ]
        if t.isMacLANEnabled && !t.lanIP.isEmpty && t.lanPort > 0 {
            lines.append("- endpoint: http://\(t.lanIP):\(t.lanPort)")
            lines.append("- auth_token_required: \(!t.authToken.isEmpty) (copy tokenized URL from Debug Studio UI bar)")
        }
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func debugAttachJIT(manager: LCDebugStudioManager) async -> LCAgentToolExecutionOutcome {
        guard let appModel = DataManager.shared.model.activeDebugApp ?? LCLiveRuntimeSessionManager.shared.activeApp else {
            return errorOutcome("No active Debug Studio or Stage app model is available for JIT attach.")
        }
        await manager.attachJIT(for: appModel)
        let status = manager.jitStatusBanner ?? "JIT attach requested for '\(appModel.displayName)'."
        return scrubbedCappedOutcome(status)
    }

    @MainActor
    private static func debugClose() -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        let runtimeSession = LCLiveRuntimeSessionManager.shared
        guard model.activeDebugApp != nil || model.activeDebugManager != nil || runtimeSession.managedDebugManager != nil else {
            return LCAgentToolExecutionOutcome(content: "No active Debug Studio session is open.")
        }
        let appName = model.activeDebugApp?.displayName ?? runtimeSession.activeAppName ?? "Debug Studio"
        runtimeSession.disconnectManagedDebugSession()
        model.activeDebugManager?.disconnect()
        model.activeDebugManager = nil
        model.activeDebugApp = nil
        return LCAgentToolExecutionOutcome(content: "Closed Debug Studio session for '\(appName)'.")
    }

    // MARK: - 3b. Rich FLEX Runtime, Heap, Notifications, DB/FS Handlers

    private static func resolveHandleOrAddr(_ args: [String: LCJSONValue]) -> String {
        let primary = trimmedArg(args, "handle_or_addr")
        if !primary.isEmpty { return primary }
        let handle = trimmedArg(args, "handle")
        if !handle.isEmpty { return handle }
        return trimmedArg(args, "address")
    }

    private static func formatJSONValuePretty(_ value: LCJSONValue) -> String {
        let obj = value.toFoundationObject()
        if JSONSerialization.isValidJSONObject(obj),
           let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return compactJSONScalar(value)
    }

    private static func compactJSONScalar(_ value: LCJSONValue) -> String {
        switch value {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d):
            if d.rounded() == d, d >= Double(Int64.min), d <= Double(Int64.max) {
                return String(Int64(d))
            }
            return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        case .array(let arr):
            return "[" + arr.map { compactJSONScalar($0) }.joined(separator: ", ") + "]"
        case .object(let dict):
            let pairs = dict.keys.sorted().map { "\($0)=\(compactJSONScalar(dict[$0] ?? .null))" }
            return "{" + pairs.joined(separator: ", ") + "}"
        }
    }

    private static func jsonFailureOutcomeIfNeeded(_ value: LCJSONValue, context: String) -> LCAgentToolExecutionOutcome? {
        guard let obj = value.objectValue else { return nil }
        if obj["ok"]?.boolValue == false {
            let err = obj["error"]?.stringValue
                ?? obj["message"]?.stringValue
                ?? "request failed"
            return scrubbedCappedOutcome("\(context): \(err)", isError: true)
        }
        if let err = obj["error"]?.stringValue, !err.isEmpty, obj["ok"] == nil {
            return scrubbedCappedOutcome("\(context): \(err)", isError: true)
        }
        return nil
    }

    @MainActor
    private static func debugUITreeRich(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let maxDepth = min(max(1, args["max_depth"]?.intValue ?? 16), 32)
        do {
            let payload = try await manager.fetchRichViewHierarchy(maxDepth: maxDepth)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Rich UI hierarchy failed") {
                return failure
            }
            let header = "Rich UI Hierarchy (maxDepth=\(maxDepth)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to fetch rich UI hierarchy: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugObjectInspect(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let target = resolveHandleOrAddr(args)
        guard !target.isEmpty else {
            return errorOutcome("Missing required parameter 'handle_or_addr' (e.g. 'obj_12' or '0x...') for object_inspect.")
        }
        do {
            let payload = try await manager.inspectRuntimeObject(handleOrAddr: target)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Object inspection failed for '\(target)'") {
                return failure
            }
            let header = "Runtime Object Inspection (\(target)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to inspect runtime object '\(target)': \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugObjectKVC(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let target = resolveHandleOrAddr(args)
        let keyPath = trimmedArg(args, "key_path")
        guard !target.isEmpty, !keyPath.isEmpty else {
            return errorOutcome("Missing required parameters 'handle_or_addr' and 'key_path' for object_kvc.")
        }
        do {
            let payload = try await manager.evaluateRuntimeKVC(handleOrAddr: target, keyPath: keyPath)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "KVC read failed for '\(target).\(keyPath)'") {
                return failure
            }
            let header = "Runtime KVC (\(target).\(keyPath)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to evaluate KVC '\(keyPath)' on '\(target)': \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugHeapChoose(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let className = trimmedArg(args, "class_name")
        guard !className.isEmpty else {
            return errorOutcome("Missing required parameter 'class_name' for heap_choose.")
        }
        let includeSubclasses = args["include_subclasses"]?.boolValue ?? true
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 200)
        do {
            let payload = try await manager.chooseHeapInstances(
                className: className,
                includeSubclasses: includeSubclasses,
                limit: limit
            )
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Heap choose failed for '\(className)'") {
                return failure
            }
            let header = "Heap Instances (class='\(className)', subclasses=\(includeSubclasses), limit=\(limit)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to search heap instances for '\(className)': \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugHeapSnapshot(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let appOnly = args["app_only"]?.boolValue ?? true
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)
        do {
            let payload = try await manager.fetchHeapSnapshot(appOnly: appOnly, limit: limit)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Heap snapshot failed") {
                return failure
            }
            let header = "Heap Snapshot (appOnly=\(appOnly), limit=\(limit)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to capture heap snapshot: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugHeapRefs(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let target = resolveHandleOrAddr(args)
        guard !target.isEmpty else {
            return errorOutcome("Missing required parameter 'handle_or_addr' for heap_refs.")
        }
        let limit = min(max(1, args["limit"]?.intValue ?? 50), 200)
        do {
            let payload = try await manager.findHeapReferences(handleOrAddr: target, limit: limit)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Heap references lookup failed for '\(target)'") {
                return failure
            }
            let header = "Heap References Retaining '\(target)' (limit=\(limit)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to find heap references for '\(target)': \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugNotificationObservers(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let appOnly = args["app_only"]?.boolValue ?? true
        let leakedOnly = args["leaked_only"]?.boolValue ?? false
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)
        do {
            let payload = try await manager.fetchNotificationObservers(
                appOnly: appOnly,
                leakedOnly: leakedOnly,
                limit: limit
            )
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Notification observers inspection failed") {
                return failure
            }
            let header = "NSNotificationCenter Observers (appOnly=\(appOnly), leakedOnly=\(leakedOnly), limit=\(limit)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to inspect NSNotificationCenter observers: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugDBList(manager: LCDebugStudioManager) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        do {
            let payload = try await manager.listRuntimeDatabases()
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Runtime database listing failed") {
                return failure
            }
            let header = "Live Sandbox SQLite / CoreData Databases:\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to list runtime databases: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugDBQuery(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let path = trimmedArg(args, "path")
        let sql = trimmedArg(args, "sql")
        guard !path.isEmpty, !sql.isEmpty else {
            return errorOutcome("Missing required parameters 'path' and 'sql' for db_query.")
        }
        let maxRows = min(max(1, args["max_rows"]?.intValue ?? 100), 500)
        do {
            let payload = try await manager.queryRuntimeDatabase(path: path, sql: sql, maxRows: maxRows)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "SQLite query failed") {
                return failure
            }
            let header = "Live SQLite Query (\(path), maxRows=\(maxRows)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to query runtime database '\(path)': \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugFSList(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let relPath = trimmedArg(args, "relative_path").isEmpty ? trimmedArg(args, "path") : trimmedArg(args, "relative_path")
        do {
            let payload = try await manager.listRuntimeSandboxFiles(relativePath: relPath)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Sandbox directory listing failed") {
                return failure
            }
            let displayPath = relPath.isEmpty ? "/" : relPath
            let header = "Live Sandbox Files (\(displayPath)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload))
        } catch {
            return errorOutcome("Failed to list live sandbox directory '\(relPath)': \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func debugFSRead(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard await ensureDebugConnected(manager) else { return notConnectedOutcome }
        let relPath = trimmedArg(args, "relative_path").isEmpty ? trimmedArg(args, "path") : trimmedArg(args, "relative_path")
        guard !relPath.isEmpty else {
            return errorOutcome("Missing required parameter 'relative_path' for fs_read.")
        }
        let maxBytes = min(max(256, args["max_bytes"]?.intValue ?? 32768), 65536)
        do {
            let payload = try await manager.readRuntimeSandboxFile(relativePath: relPath, maxBytes: maxBytes)
            if let failure = jsonFailureOutcomeIfNeeded(payload, context: "Sandbox file read failed for '\(relPath)'") {
                return failure
            }
            let header = "Live Sandbox File (\(relPath), maxBytes=\(maxBytes)):\n"
            return scrubbedCappedOutcome(header + formatJSONValuePretty(payload), maxBytes: max(maxOutputBytes, min(maxBytes, 40_960)))
        } catch {
            return errorOutcome("Failed to read live sandbox file '\(relPath)': \(error.localizedDescription)")
        }
    }

    // MARK: - 4. debug_script (JIT-Less JavaScriptCore Live Runtime Scripting)

    @MainActor
    private static func executeDebugScript(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action' (eval, start, list, or stop).")
        }

        guard let manager = DataManager.shared.model.activeDebugManager else {
            return noDebugSessionOutcome
        }
        guard await ensureDebugConnected(manager) else {
            return notConnectedOutcome
        }

        switch action {
        case "eval":
            let source = args["source"]?.stringValue ?? ""
            guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return errorOutcome("Missing required parameter 'source' for debug_script action='eval'.")
            }
            let persistHooks = args["persist_hooks"]?.boolValue ?? false
            let timeoutSeconds = min(max(0.5, args["timeout_seconds"]?.doubleValue ?? 5.0), 30.0)
            do {
                let payload = try await manager.evaluateDebugScript(
                    source: source,
                    persistHooks: persistHooks,
                    timeoutSeconds: timeoutSeconds
                )
                let isErr = payload.objectValue?["ok"]?.boolValue == false
                let header = "JIT-Less JS Script Eval (persistHooks=\(persistHooks), timeout=\(timeoutSeconds)s):\n"
                return scrubbedCappedOutcome(header + formatJSONValuePretty(payload), isError: isErr)
            } catch {
                return errorOutcome("Failed to evaluate debug script: \(error.localizedDescription)")
            }

        case "start":
            let source = args["source"]?.stringValue ?? ""
            guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return errorOutcome("Missing required parameter 'source' for debug_script action='start'.")
            }
            let timeoutSeconds = min(max(0.5, args["timeout_seconds"]?.doubleValue ?? 5.0), 30.0)
            do {
                let payload = try await manager.startDebugScript(
                    source: source,
                    timeoutSeconds: timeoutSeconds
                )
                let isErr = payload.objectValue?["ok"]?.boolValue == false
                let header = "Started Persistent JIT-Less JS Script (timeout=\(timeoutSeconds)s):\n"
                return scrubbedCappedOutcome(header + formatJSONValuePretty(payload), isError: isErr)
            } catch {
                return errorOutcome("Failed to start persistent debug script: \(error.localizedDescription)")
            }

        case "list":
            do {
                let payload = try await manager.listDebugScripts()
                let isErr = payload.objectValue?["ok"]?.boolValue == false
                var text = "Active JIT-Less JS Scripts & Recent Logs:\n" + formatJSONValuePretty(payload)
                let sseEvents = manager.inspectorStore.scriptEvents
                if !sseEvents.isEmpty {
                    let recent = sseEvents.suffix(25)
                    let eventLines = recent.map { ev -> String in
                        let ts = LCDebugFormatting.formatTimestamp(ev.timestamp)
                        let tsPart = ts.isEmpty ? "" : "[\(ts)] "
                        let sid = (ev.scriptId?.isEmpty == false) ? "[\(ev.scriptId!)] " : ""
                        let detailPart = (ev.detail?.isEmpty == false) ? " — \(ev.detail!)" : ""
                        return "- \(tsPart)\(sid)[\(ev.level.uppercased())] \(ev.message)\(detailPart)"
                    }
                    text += "\n\nRecent Streamed Script Events (\(recent.count) of \(sseEvents.count)):\n" + eventLines.joined(separator: "\n")
                }
                return scrubbedCappedOutcome(text, isError: isErr)
            } catch {
                return errorOutcome("Failed to list debug scripts: \(error.localizedDescription)")
            }

        case "stop":
            let stopAll = args["stop_all"]?.boolValue ?? false
            let scriptId = trimmedArg(args, "script_id")
            guard stopAll || !scriptId.isEmpty else {
                return errorOutcome("Provide 'script_id' or pass stop_all=true for debug_script action='stop'.")
            }
            do {
                let payload = try await manager.stopDebugScript(
                    id: scriptId.isEmpty ? nil : scriptId,
                    stopAll: stopAll
                )
                let isErr = payload.objectValue?["ok"]?.boolValue == false
                let scope = stopAll ? "all scripts" : "script '\(scriptId)'"
                let header = "Stopped JIT-Less JS Script (\(scope)):\n"
                return scrubbedCappedOutcome(header + formatJSONValuePretty(payload), isError: isErr)
            } catch {
                return errorOutcome("Failed to stop debug script: \(error.localizedDescription)")
            }

        default:
            return errorOutcome("Unknown debug_script action '\(action)'. Allowed: eval, start, list, stop.")
        }
    }

    // MARK: - Path, URL & Formatting Helpers

    private static func resolveAllowedLocalPath(_ rawPath: String) -> Resolution<URL> {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\\"), !trimmed.contains("\0") else {
            return .failure(errorOutcome("Invalid path '\(rawPath)'."))
        }

        let allowedRoots: [(prefix: String, url: URL)] = [
            ("documents/", LCPath.docPath),
            ("studioprojects/", LCPath.studioProjectsPath),
            ("appgroup/", LCPath.lcGroupDocPath),
            ("modules/", LCPath.modulePath),
            ("tmp/", FileManager.default.temporaryDirectory)
        ]

        let fm = FileManager.default

        if trimmed.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL
            for (_, root) in allowedRoots {
                let canonicalRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
                if candidate.path.hasPrefix(rootPrefix) && candidate.path != canonicalRoot {
                    return .resolved(candidate)
                }
            }
            return .failure(errorOutcome("Blocked out-of-sandbox path '\(rawPath)'. Allowed roots: Documents/, StudioProjects/, AppGroup/, and tmp/."))
        }

        let lowered = trimmed.lowercased()
        for (prefix, root) in allowedRoots {
            if lowered.hasPrefix(prefix) {
                let remainder = String(trimmed.dropFirst(prefix.count))
                do {
                    let resolved = try resolveSafeRelativePath(rootURL: root, relativePath: remainder)
                    return .resolved(resolved)
                } catch {
                    return .failure(errorOutcome(error.localizedDescription))
                }
            }
        }

        for (_, root) in allowedRoots {
            if let resolved = try? resolveSafeRelativePath(rootURL: root, relativePath: trimmed),
               fm.fileExists(atPath: resolved.path) {
                return .resolved(resolved)
            }
        }

        return .failure(errorOutcome("Could not find '\(rawPath)' inside Documents/, StudioProjects/, AppGroup/, or tmp/."))
    }

    private static func resolveSafeRelativePath(rootURL: URL, relativePath: String) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw LCStudioProjectStoreError.fileNotFound(relativePath)
        }

        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        var trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") && trimmed.count > 1 {
            trimmed.removeLast()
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
        for comp in components where comp.isEmpty || comp == "." || comp == ".." {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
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

    private static func validateGitHubHTTPSURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              let host = components.host?.lowercased(),
              host == "github.com" || host == "www.github.com",
              let url = components.url else {
            return nil
        }
        let segments = url.path.split(separator: "/").filter { !$0.isEmpty }
        return segments.count >= 2 ? url : nil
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

    private static func isConfirmed(_ args: [String: LCJSONValue]) -> Bool {
        args["confirm"]?.boolValue == true
    }

    private static func confirmRequiredOutcome(_ action: String) -> LCAgentToolExecutionOutcome {
        errorOutcome("Action '\(action)' is destructive and requires explicit confirm=true.")
    }

    private static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func fileByteSize(at url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    private static func formatDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private static func tailLines(of text: String, maxLines: Int) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(max(1, maxLines)).joined(separator: "\n")
    }

    private static func scrubbedCappedOutcome(
        _ text: String,
        maxBytes: Int = maxOutputBytes,
        isError: Bool = false
    ) -> LCAgentToolExecutionOutcome {
        let scrubbed = LCAgentKeychain.scrubSecrets(from: text)
        let capped = truncateUTF8Bytes(scrubbed, maxBytes: maxBytes)
        return LCAgentToolExecutionOutcome(content: capped, isError: isError)
    }

    private static func truncateUTF8Bytes(_ text: String, maxBytes: Int) -> String {
        let limit = max(64, maxBytes)
        guard text.utf8.count > limit else { return text }
        let suffix = "\n… [truncated to \(limit) bytes]"
        let budget = max(0, limit - suffix.utf8.count)
        var idx = text.startIndex
        var count = 0
        while idx < text.endIndex {
            let next = text.index(after: idx)
            let step = text[idx..<next].utf8.count
            if count + step > budget { break }
            count += step
            idx = next
        }
        return String(text[..<idx]) + suffix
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
