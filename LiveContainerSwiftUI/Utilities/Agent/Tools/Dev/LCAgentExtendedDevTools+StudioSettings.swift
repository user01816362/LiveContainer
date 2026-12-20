//
//  LCAgentExtendedDevTools+StudioSettings.swift
//  LiveContainerSwiftUI
//
//  Studio project and builder configuration update handlers for `studio_manage`.
//

import Foundation

extension LCAgentExtendedDevTools {
    @MainActor
    static func studioUpdateSettings(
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
}
