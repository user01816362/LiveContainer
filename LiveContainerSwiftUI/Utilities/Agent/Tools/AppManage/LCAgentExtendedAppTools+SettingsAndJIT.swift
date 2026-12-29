//
//  LCAgentExtendedAppTools+SettingsAndJIT.swift
//  LiveContainerSwiftUI
//
//  Allowlisted LiveContainer settings inspection/mutation (`livecontainer_settings`)
//  and built-in standalone JIT management tools.
//

import Foundation
import UserNotifications

extension LCAgentExtendedAppTools {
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
        .init(key: "LCDockStartCollapsed", suite: .appGroup, category: "multitask", kind: .bool(defaultValue: false)),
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
    static func executeLiveContainerSettings(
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
    static func executeJITStatus(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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
    static func executeJITListExternalApps(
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
    static func executeJITLaunchExternalApp(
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
    static func executeJITDetach() async -> LCAgentToolExecutionOutcome {
        let jit = LCBuiltInJITService.shared
        await jit.detach()
        return LCAgentToolExecutionOutcome(content: "Built-In JIT session detached (state: idle).")
    }
}
