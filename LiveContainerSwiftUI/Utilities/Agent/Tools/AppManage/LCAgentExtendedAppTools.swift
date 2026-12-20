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

import Foundation

enum LCAgentExtendedAppTools {
    static let exportsFolderName = "Exports"
    static let multiLCLaunchPriorityKey = "LCMultiLaunchPriority"
    static let maxPlistReadBytes: UInt64 = 4 * 1024 * 1024
    static let maxSQLiteRows = 200
    static let defaultSQLiteRows = 50
    static let maxSQLiteCellChars = 1024
    static let maxSQLiteBlobHexBytes = 64
    static let maxSQLiteOutputBytes = 24 * 1024
    static let maxInlinePresetsJSONBytes = 48 * 1024

    static let blockedSchemeNames: Set<String> = [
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

    // MARK: - Shared Helpers

    @MainActor
    static func ensureAuthenticated(in model: SharedModel) async -> LCAgentToolExecutionOutcome? {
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
    static func syncAppVisibilityLists(app: LCAppModel, in model: SharedModel) {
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
    static func resolveAppOrError(args: [String: LCJSONValue], in model: SharedModel) -> LCAppModel? {
        LCAgentToolRegistry.findInstalledApp(
            in: model,
            bundleId: trimmedArg(args, "bundle_id"),
            name: trimmedArg(args, "name")
        )
    }

    @MainActor
    static func resolveContainer(args: [String: LCJSONValue], on app: LCAppModel) -> LCContainer? {
        let query = trimmedArg(args, "container_folder_name")
        if query.isEmpty {
            return app.uiSelectedContainer
        }
        return matchContainer(in: app.uiContainers, query: query)
    }

    @MainActor
    static func matchContainer(in containers: [LCContainer], query: String) -> LCContainer? {
        if let hit = containers.first(where: { $0.folderName.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        if let hit = containers.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        return containers.first {
            $0.folderName.localizedCaseInsensitiveContains(query) || $0.name.localizedCaseInsensitiveContains(query)
        }
    }

    @MainActor
    static func appBusyError(app: LCAppModel, in model: SharedModel) -> String? {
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
    static func containerInUseError(app: LCAppModel, container: LCContainer, in model: SharedModel) -> String? {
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
    static func resignUnavailableReason(for app: LCAppModel) -> String? {
        if app.uiIs32bit { return "32-bit apps run under emulation and are not re-signed." }
        if app.uiDontSign { return "Signing is disabled in app settings (Don't Sign)." }
        if LCUtils.certificateData() == nil || LCSharedUtils.certificatePassword() == nil {
            return "No JIT-less signing certificate is configured."
        }
        return nil
    }

    @MainActor
    static func appNotFoundOutcome(model: SharedModel, args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
        return errorOutcome("Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available: \(sample.isEmpty ? "(none)" : sample)")
    }

    @MainActor
    static func containerNotFoundOutcome(app: LCAppModel, query: String) -> LCAgentToolExecutionOutcome {
        if query.isEmpty {
            return errorOutcome("App '\(app.displayName)' has no selected container. Specify 'container_folder_name' or create one first.")
        }
        let list = app.uiContainers.map { "\($0.name) [\($0.folderName)]" }.joined(separator: ", ")
        return errorOutcome("Container '\(query)' not found on '\(app.displayName)'. Available: \(list.isEmpty ? "(none)" : list)")
    }

    static func exportsDirectoryURL() -> URL {
        LCPath.docPath.appendingPathComponent(exportsFolderName, isDirectory: true)
    }

    static func nextAvailableFileURL(in directory: URL, fileName: String, fileManager fm: FileManager) -> URL {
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

    static func resolveSafeRelativePath(rootURL: URL, relativePath: String) throws -> URL {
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

    static func resolveAllowedPlistInputPath(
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

    static func resolveAllowedSandboxCertificatePath(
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

    static func isValidURLScheme(_ scheme: String) -> Bool {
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

    static func canonicalKey(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
            .lowercased()
    }

    static func exactInt64(_ value: LCJSONValue) -> Int64? {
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

    static func coerceStringValue(_ value: LCJSONValue) -> String? {
        switch value {
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .int(let i): return String(i)
        case .double(let d): return d.isFinite ? String(d) : nil
        default: return nil
        }
    }

    static func parseBoolString(_ raw: String) -> Bool? {
        switch raw.lowercased() {
        case "true", "1", "yes": return true
        case "false", "0", "no": return false
        default: return nil
        }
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

    private static func stringArrayProp(_ description: String) -> LCJSONValue {
        .object([
            "type": .string("array"),
            "items": .object(["type": .string("string")]),
            "description": .string(description)
        ])
    }
}
