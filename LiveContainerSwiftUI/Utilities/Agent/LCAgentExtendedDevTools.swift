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
//    export, UI events, dylibs, ObjC runtime, sandbox snapshot, Frida/LLDB info,
//    overlays, memory warning, clearing, network settings, Mac LAN, JIT, close).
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
            debugInspectDefinition
        ]
    }

    private static var studioManageDefinition: LCAgentToolDefinition {
        LCAgentToolDefinition(
            name: "studio_manage",
            description: "Manage Studio projects, build settings (non-secret; remote builder tokens are set in UI), toolchain/remote builder, builds with launch mode, diagnostics, ZIP/GitHub import-export, and iOS SDKs. Destructive actions require confirm=true.",
            inputSchema: schema(
                properties: [
                    "action": enumProp(
                        [
                            "delete_project",
                            "get_settings",
                            "update_settings",
                            "toolchain_status",
                            "test_remote_builder",
                            "build_with_mode",
                            "cancel_build",
                            "diagnostics",
                            "export_zip",
                            "import_zip",
                            "import_github",
                            "sdk_list",
                            "sdk_set_default",
                            "sdk_import",
                            "sdk_delete",
                            "sdk_clear_cache"
                        ],
                        "Studio action to perform."
                    ),
                    "project_id": prop("string", "Studio project ID (defaults to active project, except delete_project)."),
                    "mode": enumProp(
                        ["build_only", "install_and_multitask", "install_and_debug_studio"],
                        "Launch mode for build_with_mode (default build_only)."
                    ),
                    "configuration": enumProp(
                        ["debug", "release"],
                        "Optional optimization override for build_with_mode."
                    ),
                    "file_path": prop("string", "Optional relative file filter for diagnostics."),
                    "severity": enumProp(
                        ["all", "error", "warning", "note"],
                        "Optional severity filter for diagnostics."
                    ),
                    "path": prop("string", "Local path inside Documents/, StudioProjects/, AppGroup/, or tmp/ (import_zip, sdk_import archive or .sdk folder)."),
                    "repo_url": prop("string", "HTTPS github.com repository URL for import_github."),
                    "branch": prop("string", "Optional branch name for import_github."),
                    "sdk_version": prop("string", "iOS SDK version (sdk_set_default, sdk_delete, optional sdk_clear_cache)."),
                    "confirm": prop("boolean", "Must be true for delete_project, sdk_delete, and sdk_clear_cache."),
                    "settings": .object([
                        "type": .string("object"),
                        "description": .string("Non-secret LCStudioBuildSettings fields to update (update_settings)."),
                        "properties": .object([
                            "sdk_version": prop("string", "Target iOS SDK version (e.g. '27.2')."),
                            "minimum_ios_version": prop("string", "Minimum iOS deployment target (clamped to SDK)."),
                            "swift_language_version": enumProp(["5", "6"], "Swift language version."),
                            "strict_concurrency": enumProp(["minimal", "targeted", "complete"], "Strict concurrency level."),
                            "optimization_level": enumProp(["debug", "release"], "Default optimization level."),
                            "target_type": enumProp(["app", "tweak_dylib", "swift_tests"], "Build target kind."),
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
                            "preferred_backend": enumProp(["auto", "on_device", "remote_builder"], "Preferred compiler backend."),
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
                            ])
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
            description: "Inspect and control the active Debug Studio session: network bodies/replay/settings, HAR/log export, UI events, dylibs, ObjC runtime, sandbox snapshot, Frida/LLDB info, overlays, memory warning, clear buffers (confirm=true), Mac LAN toggle, JIT attach, or close session. Outputs are secret-scrubbed and capped.",
            inputSchema: schema(
                properties: [
                    "action": enumProp(
                        [
                            "network_body",
                            "replay_network",
                            "export_har",
                            "export_logs",
                            "events",
                            "dylibs",
                            "objc_search",
                            "objc_inspect",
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
                    "request_id": prop("string", "Network transaction ID or unique prefix (network_body, replay_network)."),
                    "part": enumProp(["both", "request", "response"], "Payload part for network_body (default both)."),
                    "max_bytes": prop("integer", "Max UTF-8 output bytes for network_body (default 16384, max 24576)."),
                    "redact": prop("boolean", "Redact sensitive headers/bodies (network_body, export_har; default true)."),
                    "level": enumProp(["all", "error", "warning", "info", "debug", "fault"], "Optional log level filter for export_logs."),
                    "kind": prop("string", "Optional UI event kind filter for events."),
                    "query": prop("string", "Search query (objc_search, events)."),
                    "filter": prop("string", "Substring filter on dylib name/path (dylibs)."),
                    "include_system": prop("boolean", "Include system images in dylibs (default false unless filter is set)."),
                    "class_name": prop("string", "Objective-C class name for objc_inspect."),
                    "path": prop("string", "Optional substring/prefix filter on sandbox snapshot files."),
                    "section": enumProp(["all", "files", "defaults", "keychain"], "Sandbox snapshot section (default all)."),
                    "limit": prop("integer", "Max items returned (events: 50/200; dylibs/objc_search: 100/500; sandbox: 150/500)."),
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
        case "delete_project":
            return studioDeleteProject(args: args)
        case "get_settings":
            return studioGetSettings(args: args, activeProjectId: activeProjectId)
        case "update_settings":
            return studioUpdateSettings(args: args, activeProjectId: activeProjectId)
        case "toolchain_status":
            return studioToolchainStatus(args: args, activeProjectId: activeProjectId)
        case "test_remote_builder":
            return await studioTestRemoteBuilder(args: args, activeProjectId: activeProjectId)
        case "build_with_mode":
            return await studioBuildWithMode(
                args: args,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            )
        case "cancel_build":
            return studioCancelBuild()
        case "diagnostics":
            return studioDiagnostics(args: args, activeProjectId: activeProjectId)
        case "export_zip":
            return await studioExportZip(args: args, activeProjectId: activeProjectId)
        case "import_zip":
            return await studioImportZip(args: args)
        case "import_github":
            return await studioImportGitHub(args: args)
        case "sdk_list":
            return studioSDKList()
        case "sdk_set_default":
            return studioSDKSetDefault(args: args)
        case "sdk_import":
            return await studioSDKImport(args: args, progressHandler: progressHandler)
        case "sdk_delete":
            return await studioSDKDelete(args: args)
        case "sdk_clear_cache":
            return await studioSDKClearCache(args: args)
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

        let hasToken = LCAgentKeychain.hasRemoteBuilderToken(for: projectId)
        let isSDKInstalled = sdkManager.installedSDKs.contains { $0.version == settings.sdkVersion }
        let validTargets = sdkManager.validDeploymentTargets(for: settings.sdkVersion)
        let trimmedURL = settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let scrubbedURL = trimmedURL.isEmpty
            ? "(not configured)"
            : LCAgentKeychain.scrubSecrets(from: trimmedURL)

        var lines: [String] = [
            "Studio Build Settings: \(project.name) (\(project.id))",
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

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func studioUpdateSettings(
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

        guard let patch = args["settings"]?.objectValue, !patch.isEmpty else {
            return errorOutcome("Missing or empty required object parameter 'settings'.")
        }

        let buildManager = LCStudioBuildManager.shared
        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()

        var settings = buildManager.loadSettings(for: projectId)
        settings.remoteBuilderToken = ""

        var changes: [String] = []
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
                      raw == "debug" || raw == "release" else {
                    errors.append("optimization_level: expected 'debug' or 'release'.")
                    continue
                }
                let before = settings.optimizationLevel
                settings.optimizationLevel = raw
                changes.append("optimization_level: \(before) -> \(raw)")

            case "target_type":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      let parsed = LCStudioTargetType(rawValue: raw) else {
                    errors.append("target_type: expected 'app', 'tweak_dylib', or 'swift_tests'.")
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

            case "preferred_backend":
                guard let raw = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      let parsed = LCStudioToolchainBackendKind(rawValue: raw) else {
                    errors.append("preferred_backend: expected 'auto', 'on_device', or 'remote_builder'.")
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

            case "remote_builder_token":
                errors.append("remote_builder_token: remote builder tokens must be entered directly in Studio Build Settings UI (Keychain).")

            default:
                errors.append("\(key): unknown setting key.")
            }
        }

        guard errors.isEmpty else {
            return errorOutcome("Refused to save Studio settings due to validation error(s):\n- " + errors.joined(separator: "\n- "))
        }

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
        buildManager.saveSettings(settings, for: projectId, remoteToken: nil)

        let hasToken = LCAgentKeychain.hasRemoteBuilderToken(for: projectId)
        var lines: [String] = ["Updated Studio build settings for '\(project.name)' (\(project.id)):"]
        lines.append(contentsOf: changes.map { "- \($0)" })
        for note in notes {
            lines.append("- note: \(note)")
        }
        lines.append("- has_remote_builder_token: \(hasToken)")
        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func studioToolchainStatus(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let buildManager = LCStudioBuildManager.shared
        let sdkManager = LCSDKManager.shared
        buildManager.refreshToolchainAvailability()
        sdkManager.reloadSDKs()

        let avail = buildManager.toolchainAvailability
        var lines: [String] = [
            "Studio Toolchain Status:",
            "- on_device_available: \(avail.onDeviceFrameworkPresent)",
            "- description: \(avail.description)"
        ]
        if let path = avail.onDevicePath {
            lines.append("- on_device_path: \(path)")
        }
        lines.append("- is_building: \(buildManager.isBuilding)\(buildManager.buildStatus.isEmpty ? "" : " (\(buildManager.buildStatus))")")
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
            lines.append("  - preferred_backend: \(settings.preferredBackend.rawValue)")
            lines.append("  - configured_sdk: \(settings.sdkVersion) (resolved_local=\(resolvedSDK?.version ?? "none"))")
            lines.append("  - remote_builder_url: \(remoteURL)")
            lines.append("  - remote_builder_auth_mode: \(settings.remoteBuilderAuthMode.rawValue)")
            lines.append("  - has_remote_builder_token: \(LCAgentKeychain.hasRemoteBuilderToken(for: projectId))")
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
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
        case "install_and_multitask", "installandmultitask", "run":
            launchMode = .installAndMultitask
        case "install_and_debug_studio", "installanddebugstudio", "debug":
            launchMode = .installAndDebugStudio
        default:
            return errorOutcome("Invalid mode '\(rawMode)'. Allowed: build_only, install_and_multitask, install_and_debug_studio.")
        }

        let rawConfig = trimmedArg(args, "configuration").lowercased()
        let optimizationOverride: String?
        switch rawConfig {
        case "":
            optimizationOverride = nil
        case "debug", "release":
            optimizationOverride = rawConfig
        default:
            return errorOutcome("Invalid configuration '\(rawConfig)'. Allowed: debug, release.")
        }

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
            optimizationOverride: optimizationOverride
        )
        progressHandler?("Build finished", result.summaryText)

        var lines: [String] = [
            result.summaryText,
            "- project_id: \(result.projectId)",
            "- succeeded: \(result.succeeded)",
            "- mode: \(launchMode.rawValue)",
            "- backend: \(result.backendUsed)",
            "- sdk: iOS \(result.sdkVersion) (min iOS \(result.minimumIOSVersion))",
            "- duration_seconds: \(String(format: "%.2f", max(0, result.durationSeconds)))"
        ]
        if let appPath = result.outputAppPath { lines.append("- output_app_path: \(appPath)") }
        if let dylibPath = result.outputDylibPath { lines.append("- output_dylib_path: \(dylibPath)") }
        if let ipaPath = result.outputIPAPath { lines.append("- output_ipa_path: \(ipaPath)") }
        if let bundleId = result.installedBundleId { lines.append("- installed_bundle_id: \(bundleId)") }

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
    private static func studioSDKList() -> LCAgentToolExecutionOutcome {
        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()
        let installedVersions = Set(sdkManager.installedSDKs.map(\.version))

        var lines: [String] = [
            "iOS SDK Manager:",
            "- default_sdk_version: \(sdkManager.defaultSDKVersion)",
            "- is_importing: \(sdkManager.isImporting)",
            "- installed (\(sdkManager.installedSDKs.count)):"
        ]
        if sdkManager.installedSDKs.isEmpty {
            lines.append("  (none installed)")
        } else {
            for sdk in sdkManager.installedSDKs {
                let marker = sdk.version == sdkManager.defaultSDKVersion ? " [DEFAULT]" : ""
                let range: String
                if let first = sdk.validDeploymentTargets.first, let last = sdk.validDeploymentTargets.last {
                    range = first == last ? "iOS \(first)" : "iOS \(first)-\(last)"
                } else {
                    range = "iOS"
                }
                lines.append("  - \(sdk.version) (\(sdk.displayName))\(marker) | \(range) | \(formatBytes(sdk.installedBytes)) | source=\(sdk.sourceKind) | tbd_arm64=\(sdk.tbdNormalizedForArm64) | swift_testing=\(sdk.hasSwiftTesting)")
            }
        }

        lines.append("- catalog (\(LCSDKCatalogEntry.builtInCatalog.count)):")
        for entry in LCSDKCatalogEntry.builtInCatalog {
            let status = installedVersions.contains(entry.version) ? "installed" : "not_installed"
            lines.append("  - \(entry.version) (\(entry.xcodeVersionLabel), min iOS \(entry.minimumDeploymentTarget), ~\(entry.installedSizeMB) MB) [\(status)]")
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    private static func studioSDKSetDefault(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let version = trimmedArg(args, "sdk_version")
        guard !version.isEmpty else {
            return errorOutcome("Missing required parameter 'sdk_version' for sdk_set_default.")
        }

        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()
        guard sdkManager.installedSDKs.contains(where: { $0.version == version }) else {
            let installed = sdkManager.installedSDKs.map(\.version).joined(separator: ", ")
            return errorOutcome("SDK '\(version)' is not installed. Installed SDKs: \(installed.isEmpty ? "(none)" : installed).")
        }

        sdkManager.setDefaultSDK(version)
        return LCAgentToolExecutionOutcome(content: "Set default Studio iOS SDK to \(version).")
    }

    @MainActor
    private static func studioSDKImport(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let rawPath = trimmedArg(args, "path")
        guard !rawPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for sdk_import (local .sdk.zip archive or .sdk folder; remote URL downloads are not supported by LCSDKManager).")
        }

        let sourceURL: URL
        switch resolveAllowedLocalPath(rawPath) {
        case .resolved(let url): sourceURL = url
        case .failure(let err): return err
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &isDir) else {
            return errorOutcome("SDK archive or folder not found at '\(rawPath)'.")
        }

        let sdkManager = LCSDKManager.shared
        let progressTask: Task<Void, Never>?
        if let progressHandler {
            progressHandler("Importing SDK…", sourceURL.lastPathComponent)
            progressTask = Task { @MainActor in
                var lastDetail = ""
                while !Task.isCancelled {
                    if sdkManager.isImporting {
                        let pct = Int((min(max(sdkManager.importProgress, 0), 1) * 100).rounded())
                        let detail = "\(pct)% · \(sdkManager.importStatus)"
                        if detail != lastDetail {
                            lastDetail = detail
                            progressHandler("Importing SDK…", detail)
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        } else {
            progressTask = nil
        }
        defer { progressTask?.cancel() }

        do {
            let installed: LCInstalledSDK
            if isDir.boolValue {
                installed = try await sdkManager.importSDKFolder(from: sourceURL)
            } else {
                installed = try await sdkManager.importSDKArchive(from: sourceURL)
            }
            return LCAgentToolExecutionOutcome(
                content: """
                Imported \(installed.displayName):
                - version: \(installed.version)
                - platform: \(installed.platformName)
                - size: \(formatBytes(installed.installedBytes))
                - tbd_normalized_for_arm64: \(installed.tbdNormalizedForArm64)
                - default_sdk_version: \(sdkManager.defaultSDKVersion)
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioSDKDelete(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("sdk_delete")
        }
        let version = trimmedArg(args, "sdk_version")
        guard !version.isEmpty else {
            return errorOutcome("Missing required parameter 'sdk_version' for sdk_delete.")
        }

        let sdkManager = LCSDKManager.shared
        sdkManager.reloadSDKs()
        let affected = sdkManager.projectsUsingSDK(version: version).map(\.name)

        do {
            try await sdkManager.deleteSDK(version: version)
            var lines: [String] = [
                "Deleted iOS \(version) SDK and its module cache.",
                "- default_sdk_version: \(sdkManager.defaultSDKVersion)"
            ]
            if !affected.isEmpty {
                lines.append("- projects_previously_configured: \(affected.joined(separator: ", "))")
            }
            return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioSDKClearCache(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("sdk_clear_cache")
        }
        let versionArg = trimmedArg(args, "sdk_version")
        let version: String? = versionArg.isEmpty ? nil : versionArg

        do {
            let freed = try await LCSDKManager.shared.clearModuleCache(for: version)
            let scope = version.map { "iOS \($0) SDK" } ?? "all iOS SDKs"
            return LCAgentToolExecutionOutcome(
                content: "Cleared Studio module cache for \(scope) (freed \(formatBytes(freed)))."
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
        guard manager.isConnected else { return notConnectedOutcome }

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
        guard manager.isConnected else { return notConnectedOutcome }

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
        guard manager.isConnected else { return notConnectedOutcome }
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
        if manager.isConnected {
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
        guard manager.isConnected else { return notConnectedOutcome }
        await manager.loadDylibs()

        let filter = trimmedArg(args, "filter")
        let includeSystem = args["include_system"]?.boolValue ?? !filter.isEmpty
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)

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
        guard manager.isConnected else { return notConnectedOutcome }
        let query = trimmedArg(args, "query")
        let limit = min(max(1, args["limit"]?.intValue ?? 100), 500)

        await manager.searchObjCClasses(query: query)
        let matches = manager.inspectorStore.objcClasses
        let slice = Array(matches.prefix(limit))

        var lines: [String] = ["ObjC classes matching '\(query)' (showing \(slice.count) of \(matches.count)):"]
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
        guard manager.isConnected else { return notConnectedOutcome }
        let className = trimmedArg(args, "class_name")
        guard !className.isEmpty else {
            return errorOutcome("Missing required parameter 'class_name' for objc_inspect.")
        }

        let previous = manager.inspectorStore.selectedClassDetail
        manager.inspectorStore.selectedClassDetail = nil
        defer { manager.inspectorStore.selectedClassDetail = previous }
        await manager.inspectObjCClass(className)

        guard let detail = manager.inspectorStore.selectedClassDetail,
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

    @MainActor
    private static func debugSandbox(
        manager: LCDebugStudioManager,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        guard manager.isConnected else { return notConnectedOutcome }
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
        guard manager.isConnected else { return notConnectedOutcome }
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
        guard manager.isConnected else { return notConnectedOutcome }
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
        guard manager.isConnected else { return notConnectedOutcome }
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
        guard manager.isConnected else { return notConnectedOutcome }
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
        guard manager.isConnected else { return notConnectedOutcome }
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
        guard let appModel = DataManager.shared.model.activeDebugApp else {
            return errorOutcome("No active Debug Studio app model is available for JIT attach.")
        }
        await manager.attachJIT(for: appModel)
        let status = manager.jitStatusBanner ?? "JIT attach requested for '\(appModel.displayName)'."
        return scrubbedCappedOutcome(status)
    }

    @MainActor
    private static func debugClose() -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard model.activeDebugApp != nil || model.activeDebugManager != nil else {
            return LCAgentToolExecutionOutcome(content: "No active Debug Studio session is open.")
        }
        let appName = model.activeDebugApp?.displayName ?? "Debug Studio"
        model.activeDebugManager?.disconnect()
        model.activeDebugManager = nil
        model.activeDebugApp = nil
        return LCAgentToolExecutionOutcome(content: "Closed Debug Studio session for '\(appName)'.")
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
