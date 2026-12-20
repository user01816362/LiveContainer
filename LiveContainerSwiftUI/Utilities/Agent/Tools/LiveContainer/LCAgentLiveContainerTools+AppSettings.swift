//
//  LCAgentLiveContainerTools+AppSettings.swift
//  LiveContainerSwiftUI
//
//  Installed app settings mutation (`app_update_settings`) and boolean/key normalization helpers.
//

import Foundation

extension LCAgentLiveContainerTools {
    // MARK: - 2. app_update_settings

    @MainActor
    static func executeAppUpdateSettings(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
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
}
