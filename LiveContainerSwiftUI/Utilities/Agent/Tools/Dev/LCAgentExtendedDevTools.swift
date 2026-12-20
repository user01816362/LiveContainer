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
    static let maxOutputBytes = 24 * 1024
    static let defaultNetworkBodyBytes = 16_384
    static let maxNetworkBodyBytes = 24_576
    static let sensitiveHeaderNames: Set<String> = [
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

    enum Resolution<T: Sendable>: Sendable {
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

    // MARK: - Path, URL & Formatting Helpers

    static func resolveAllowedLocalPath(_ rawPath: String) -> Resolution<URL> {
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

    static func validateGitHubHTTPSURL(_ raw: String) -> URL? {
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

    static func isConfirmed(_ args: [String: LCJSONValue]) -> Bool {
        args["confirm"]?.boolValue == true
    }

    static func confirmRequiredOutcome(_ action: String) -> LCAgentToolExecutionOutcome {
        errorOutcome("Action '\(action)' is destructive and requires explicit confirm=true.")
    }

    static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        args[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func fileByteSize(at url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }

    static func formatDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func tailLines(of text: String, maxLines: Int) -> String {
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        return lines.suffix(max(1, maxLines)).joined(separator: "\n")
    }

    static func scrubbedCappedOutcome(
        _ text: String,
        maxBytes: Int = maxOutputBytes,
        isError: Bool = false
    ) -> LCAgentToolExecutionOutcome {
        let scrubbed = LCAgentKeychain.scrubSecrets(from: text)
        let capped = truncateUTF8Bytes(scrubbed, maxBytes: maxBytes)
        return LCAgentToolExecutionOutcome(content: capped, isError: isError)
    }

    static func truncateUTF8Bytes(_ text: String, maxBytes: Int) -> String {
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
}
