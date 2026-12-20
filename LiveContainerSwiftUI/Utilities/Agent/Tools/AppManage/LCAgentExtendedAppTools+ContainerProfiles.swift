//
//  LCAgentExtendedAppTools+ContainerProfiles.swift
//  LiveContainerSwiftUI
//
//  Container privacy/spoof profile routing, audit/autofix, telemetry,
//  device catalog, preset management, and device capture helpers.
//

import AVFoundation
import Combine
import Darwin
import Foundation
import Metal
import UIKit

extension LCAgentExtendedAppTools {
    // MARK: - 2. container_profile_manage

    @MainActor
    static func executeContainerProfileManage(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        switch action {
        case "list_catalog":
            return profileListCatalog()
        case "list_presets":
            return profileListPresets()
        case "rename_preset":
            return profileRenamePreset(args: args)
        case "delete_preset":
            return profileDeletePreset(args: args)
        case "set_default_policy":
            return profileSetDefaultPolicy(args: args)
        case "apply_default_to_all":
            return profileApplyDefaultToAll(args: args)
        case "export_presets_json":
            return profileExportPresetsJSON()
        case "import_presets_json":
            return profileImportPresetsJSON(args: args)
        case "get", "update", "audit", "autofix", "telemetry", "apply_hardware", "apply_current_device", "apply_preset", "randomize", "save_preset":
            return await executeContainerTargetedProfileAction(action: action, args: args)
        default:
            return errorOutcome("Unknown container_profile_manage action '\(action)'.")
        }
    }

    @MainActor
    private static func executeContainerTargetedProfileAction(
        action: String,
        args: [String: LCJSONValue]
    ) async -> LCAgentToolExecutionOutcome {
        let model = DataManager.shared.model
        guard let app = resolveAppOrError(args: args, in: model) else {
            return appNotFoundOutcome(model: model, args: args)
        }
        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }
        guard let container = resolveContainer(args: args, on: app) else {
            return containerNotFoundOutcome(app: app, query: trimmedArg(args, "container_folder_name"))
        }

        let stopAccess: () -> Void
        do {
            (_, stopAccess) = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
        } catch {
            return errorOutcome("Unable to access container '\(container.name)': \(error.localizedDescription)")
        }
        defer { stopAccess() }

        container.loadName()

        switch action {
        case "get":
            return profileGet(app: app, container: container)
        case "telemetry":
            return profileTelemetry(container: container)
        case "audit":
            let report = LCProfileLeakAnalyzer.analyze(
                container: container,
                dontInjectModuleLoader: app.uiDontInjectModuleLoader,
                dontLoadModuleLoader: app.uiDontLoadModuleLoader
            )
            return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: formatAuditReport(report, container: container)))
        case "save_preset":
            let presetName = trimmedArg(args, "preset_name")
            guard !presetName.isEmpty else {
                return errorOutcome("save_preset requires a non-empty 'preset_name'.")
            }
            let saved = LCProfilePresetStore.shared.saveCustomPreset(name: presetName, from: container)
            return LCAgentToolExecutionOutcome(content: "Saved custom preset '\(saved.name)' (id: \(saved.id), \(saved.subtitle)).")
        default:
            break
        }

        // Mutating container profile actions
        if let busy = containerInUseError(app: app, container: container, in: model) {
            return errorOutcome(busy)
        }

        switch action {
        case "update":
            return profileUpdate(args: args, app: app, container: container)
        case "autofix":
            let before = LCProfileLeakAnalyzer.analyze(
                container: container,
                dontInjectModuleLoader: app.uiDontInjectModuleLoader,
                dontLoadModuleLoader: app.uiDontLoadModuleLoader
            )
            LCProfileLeakAnalyzer.autoFixCoherence(for: container)
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            let after = LCProfileLeakAnalyzer.analyze(
                container: container,
                dontInjectModuleLoader: app.uiDontInjectModuleLoader,
                dontLoadModuleLoader: app.uiDontLoadModuleLoader
            )
            let summary = "Auto-fixed coherence for '\(container.name)'.\nBefore: \(before.status.title) (\(before.findings.count) finding(s))\nAfter:  \(after.status.title) (\(after.findings.count) finding(s))\n\n\(formatAuditReport(after, container: container))"
            return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: summary))
        case "apply_hardware":
            let query = trimmedArg(args, "model")
            guard !query.isEmpty else {
                return errorOutcome("apply_hardware requires 'model' (variantId, hwMachine, or marketingName).")
            }
            guard let spec = matchHardwareSpec(query) else {
                let sample = LCDeviceModelSpec.all.map(\.variantId).joined(separator: ", ")
                return errorOutcome("Hardware model '\(query)' not found. Available variantIds: \(sample)")
            }
            let osOverride = trimmedArg(args, "os_version")
            if !osOverride.isEmpty && !LCContainerView.isValidSystemVersion(osOverride) {
                return errorOutcome("Invalid os_version '\(osOverride)'. Expected format like '27', '27.2', or '27.2.1'.")
            }
            container.spoofProfileEnabled = true
            container.applyHardwareSpec(spec, osVersionOverride: osOverride.isEmpty ? nil : osOverride)
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            return LCAgentToolExecutionOutcome(content: "Applied hardware '\(spec.marketingName)' (\(spec.variantId), \(spec.shortSummary), \(container.spoofSystemName) \(container.spoofSystemVersion)) to '\(container.name)'.")
        case "apply_current_device":
            container.spoofProfileEnabled = true
            applyCurrentDeviceProfileValues(to: container)
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            return LCAgentToolExecutionOutcome(
                content: "Applied current host device profile values to '\(container.name)': \(container.spoofDeviceName) (\(container.spoofHardwareModel) / \(container.spoofBoardModel)), \(container.spoofSystemName) \(container.spoofSystemVersion), locale \(container.spoofLocaleIdentifier), tz \(container.spoofTimeZoneIdentifier), GPU \(container.spoofGPUName), IDFV \(container.spoofedIdentifier ?? "none")."
            )
        case "apply_preset":
            let query = trimmedArg(args, "preset_id")
            guard !query.isEmpty else {
                return errorOutcome("apply_preset requires 'preset_id' (preset ID or name).")
            }
            guard let preset = matchPreset(query) else {
                let sample = LCProfilePresetStore.shared.allPresets.map(\.id).joined(separator: ", ")
                return errorOutcome("Preset '\(query)' not found. Available: \(sample)")
            }
            preset.apply(to: container)
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            return LCAgentToolExecutionOutcome(content: "Applied preset '\(preset.name)' (\(preset.id)) to '\(container.name)' with fresh unique identifiers.")
        case "randomize":
            let isPad = args["is_pad"]?.boolValue
            container.spoofProfileEnabled = true
            LCContainerView.applyRandomDeviceProfile(to: container, isPad: isPad)
            container.spoofWebCanvasSeed = String(format: "0x%08X", UInt32.random(in: 1...UInt32.max))
            do {
                try persistContainerProfile(app: app, container: container)
            } catch {
                return errorOutcome(error.localizedDescription)
            }
            return LCAgentToolExecutionOutcome(content: "Randomized coherent profile for '\(container.name)': \(container.spoofDeviceName) (\(container.spoofHardwareModel) / \(container.spoofBoardModel)), \(container.spoofSystemName) \(container.spoofSystemVersion), locale \(container.spoofLocaleIdentifier), tz \(container.spoofTimeZoneIdentifier), IDFV \(container.spoofedIdentifier ?? "none").")
        default:
            return errorOutcome("Unsupported action '\(action)'.")
        }
    }

    @MainActor
    private static func profileGet(app: LCAppModel, container: LCContainer) -> LCAgentToolExecutionOutcome {
        var dict: [String: Any] = [:]
        dict["app"] = app.displayName
        dict["bundleIdentifier"] = app.bundleIdentifier
        dict["dontInjectModuleLoader"] = app.uiDontInjectModuleLoader
        dict["folderName"] = container.folderName
        dict["name"] = container.name
        dict["isShared"] = container.isShared
        dict["isExternal"] = container.storageBookMark != nil
        dict["isolateAppGroup"] = container.isolateAppGroup
        dict["isolateWebViewData"] = container.isolateWebViewData
        dict["strictTestMode"] = container.strictTestMode
        dict["strictAutoWipeOnExit"] = container.strictAutoWipeOnExit
        dict["blockDeviceInfoReads"] = container.blockDeviceInfoReads
        dict["spoofProfileEnabled"] = container.spoofProfileEnabled
        dict["spoofIdentifierForVendor"] = container.spoofIdentifierForVendor
        dict["spoofedIdentifier"] = container.spoofedIdentifier ?? ""
        dict["rotateSpoofProfileOnLaunch"] = container.rotateSpoofProfileOnLaunch
        dict["rotateOSMajorVersions"] = container.rotateOSMajorVersions
        dict["rotateUsesRealDeviceTemplates"] = container.rotateUsesRealDeviceTemplates

        var categories: [String: Bool] = [:]
        categories["spoofIdentityCategoryEnabled"] = container.spoofIdentityCategoryEnabled
        categories["spoofSystemCategoryEnabled"] = container.spoofSystemCategoryEnabled
        categories["spoofDisplayCategoryEnabled"] = container.spoofDisplayCategoryEnabled
        categories["spoofLocaleCategoryEnabled"] = container.spoofLocaleCategoryEnabled
        categories["spoofBatteryCategoryEnabled"] = container.spoofBatteryCategoryEnabled
        categories["spoofTelephonyCategoryEnabled"] = container.spoofTelephonyCategoryEnabled
        categories["spoofNetworkHeadersCategoryEnabled"] = container.spoofNetworkHeadersCategoryEnabled
        categories["spoofAccessibilityCategoryEnabled"] = container.spoofAccessibilityCategoryEnabled
        categories["spoofStorageCategoryEnabled"] = container.spoofStorageCategoryEnabled
        categories["spoofNetworkEnvironmentCategoryEnabled"] = container.spoofNetworkEnvironmentCategoryEnabled
        categories["spoofAudioCategoryEnabled"] = container.spoofAudioCategoryEnabled
        categories["spoofGraphicsCategoryEnabled"] = container.spoofGraphicsCategoryEnabled
        categories["spoofWebViewCategoryEnabled"] = container.spoofWebViewCategoryEnabled
        categories["spoofAppPrivacyCategoryEnabled"] = container.spoofAppPrivacyCategoryEnabled
        categories["spoofSensorsAndUserDataCategoryEnabled"] = container.spoofSensorsAndUserDataCategoryEnabled
        dict["categories"] = categories

        dict["spoofDeviceVariantId"] = container.spoofDeviceVariantId
        dict["spoofDeviceName"] = container.spoofDeviceName
        dict["spoofDeviceModel"] = container.spoofDeviceModel
        dict["spoofHardwareModel"] = container.spoofHardwareModel
        dict["spoofBoardModel"] = container.spoofBoardModel
        dict["spoofHostName"] = container.spoofHostName
        dict["spoofSystemName"] = container.spoofSystemName
        dict["spoofSystemVersion"] = container.spoofSystemVersion
        dict["spoofKernelVersion"] = container.spoofKernelVersion
        dict["spoofBootTime"] = container.spoofBootTime
        dict["spoofCPUType"] = container.spoofCPUType
        dict["spoofCPUSubtype"] = container.spoofCPUSubtype
        dict["spoofProcessorCount"] = container.spoofProcessorCount
        dict["spoofPhysicalMemory"] = container.spoofPhysicalMemory
        dict["spoofThermalState"] = container.spoofThermalState
        dict["spoofLocaleIdentifier"] = container.spoofLocaleIdentifier
        dict["spoofTimeZoneIdentifier"] = container.spoofTimeZoneIdentifier
        dict["spoofBatteryLevel"] = container.spoofBatteryLevel
        dict["spoofBatteryState"] = container.spoofBatteryState
        dict["spoofLowPowerModeEnabled"] = container.spoofLowPowerModeEnabled
        dict["spoofSubscriberIdentifier"] = container.spoofSubscriberIdentifier
        dict["spoofSubscriberCarrierTokenBase64"] = container.spoofSubscriberCarrierTokenBase64
        dict["spoofSubscriberSIMInsertedEnabled"] = container.spoofSubscriberSIMInsertedEnabled
        dict["spoofSubscriberSIMInserted"] = container.spoofSubscriberSIMInserted
        dict["spoofRadioAccessTechnology"] = container.spoofRadioAccessTechnology
        dict["spoofScreenWidth"] = container.spoofScreenWidth
        dict["spoofScreenHeight"] = container.spoofScreenHeight
        dict["spoofScreenScale"] = container.spoofScreenScale
        dict["spoofScreenNativeScale"] = container.spoofScreenNativeScale
        dict["spoofMaximumFramesPerSecond"] = container.spoofMaximumFramesPerSecond
        dict["spoofScreenBrightness"] = container.spoofScreenBrightness
        dict["spoofUserInterfaceStyle"] = container.spoofUserInterfaceStyle
        dict["spoofAccessibilityContrast"] = container.spoofAccessibilityContrast
        dict["spoofDisplayGamut"] = container.spoofDisplayGamut
        dict["spoofHorizontalSizeClass"] = container.spoofHorizontalSizeClass
        dict["spoofVerticalSizeClass"] = container.spoofVerticalSizeClass
        dict["spoofPreferredContentSizeCategory"] = container.spoofPreferredContentSizeCategory
        dict["spoofSafeAreaTop"] = container.spoofSafeAreaTop
        dict["spoofSafeAreaLeft"] = container.spoofSafeAreaLeft
        dict["spoofSafeAreaBottom"] = container.spoofSafeAreaBottom
        dict["spoofSafeAreaRight"] = container.spoofSafeAreaRight
        dict["spoofStorageTotalCapacity"] = container.spoofStorageTotalCapacity
        dict["spoofStorageAvailableCapacity"] = container.spoofStorageAvailableCapacity
        dict["spoofStorageVolumeName"] = container.spoofStorageVolumeName
        dict["spoofStorageVolumeUUID"] = container.spoofStorageVolumeUUID
        dict["spoofStorageFileCreationTime"] = container.spoofStorageFileCreationTime
        dict["spoofStorageVolumeCreationTime"] = container.spoofStorageVolumeCreationTime
        dict["spoofGPUName"] = container.spoofGPUName
        dict["spoofGPUWorkingSetSize"] = container.spoofGPUWorkingSetSize
        dict["spoofGraphicsSupportsRayTracing"] = container.spoofGraphicsSupportsRayTracing
        dict["spoofGraphicsSupportsAllFamilies"] = container.spoofGraphicsSupportsAllFamilies
        dict["spoofAudioOutputVolume"] = container.spoofAudioOutputVolume
        dict["spoofAudioSampleRate"] = container.spoofAudioSampleRate
        dict["spoofAudioOutputLatency"] = container.spoofAudioOutputLatency
        dict["spoofAudioInputLatency"] = container.spoofAudioInputLatency
        dict["spoofAudioOtherPlaying"] = container.spoofAudioOtherPlaying
        dict["spoofAudioOutputChannels"] = container.spoofAudioOutputChannels
        dict["spoofAudioInputChannels"] = container.spoofAudioInputChannels
        dict["spoofCustomUserAgent"] = container.spoofCustomUserAgent
        dict["spoofWebGLVendor"] = container.spoofWebGLVendor
        dict["spoofWebGLRenderer"] = container.spoofWebGLRenderer
        dict["spoofWebCanvasSeed"] = container.spoofWebCanvasSeed
        dict["spoofWebColorDepth"] = container.spoofWebColorDepth
        dict["spoofFeatureOverrides"] = container.spoofFeatureOverrides
        dict["hasTelemetry"] = container.loadTelemetrySnapshot() != nil

        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to serialize container profile.")
        }
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: text))
    }

    @MainActor
    private static func profileTelemetry(container: LCContainer) -> LCAgentToolExecutionOutcome {
        guard let t = container.loadTelemetrySnapshot() else {
            return LCAgentToolExecutionOutcome(content: "No runtime profile telemetry recorded yet for '\(container.name)'.")
        }
        let lines = [
            "Telemetry for '\(container.name)' [\(container.folderName)]:",
            "- spoofProfileEnabled: \(t.spoofProfileEnabled)",
            "- blockDeviceInfoReads: \(t.blockDeviceInfoReads)",
            "- realHostMachine: \(t.realHostMachine)",
            "- spoofedHardwareModel: \(t.spoofedHardwareModel)",
            "- spoofedBoardModel: \(t.spoofedBoardModel)",
            "- spoofedSystemVersion: \(t.spoofedSystemVersion)",
            "- hardwareInterceptions: \(t.hardwareInterceptions)",
            "- networkInterceptions: \(t.networkInterceptions)",
            "- webkitInterceptions: \(t.webkitInterceptions)",
            "- totalInterceptions: \(t.totalInterceptions)",
            "- updatedAt: \(formatDate(t.updatedAt))"
        ]
        return LCAgentToolExecutionOutcome(content: LCAgentKeychain.scrubSecrets(from: lines.joined(separator: "\n")))
    }

    private static func profileListCatalog() -> LCAgentToolExecutionOutcome {
        let lines = LCDeviceModelSpec.all.map { spec in
            "- \(spec.variantId): \(spec.marketingName) [\(spec.groupKind.rawValue)] — \(spec.shortSummary), \(spec.gpuName), minOS \(spec.minOSMajor)"
        }
        return LCAgentToolExecutionOutcome(content: "Hardware catalog (\(LCDeviceModelSpec.all.count) models):\n" + lines.joined(separator: "\n"))
    }

    @MainActor
    private static func profileListPresets() -> LCAgentToolExecutionOutcome {
        let store = LCProfilePresetStore.shared
        var lines: [String] = [
            "Global default policy: \(store.globalDefaultMode.rawValue) (presetId: \(store.globalDefaultPresetId))",
            ""
        ]
        lines.append("Custom presets (\(store.customPresets.count)):")
        if store.customPresets.isEmpty {
            lines.append("  (none)")
        } else {
            for p in store.customPresets {
                lines.append("  - \(p.id) | \(p.name) — \(p.subtitle)")
            }
        }
        lines.append("")
        lines.append("Built-in presets (\(store.builtInPresets.count)):")
        for p in store.builtInPresets {
            lines.append("  - \(p.id) | \(p.name) — \(p.subtitle)")
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }

    @MainActor
    private static func profileRenamePreset(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let query = trimmedArg(args, "preset_id")
        let newName = trimmedArg(args, "preset_name")
        guard !query.isEmpty, !newName.isEmpty else {
            return errorOutcome("rename_preset requires both 'preset_id' and 'preset_name'.")
        }
        guard let preset = matchPreset(query) else {
            return errorOutcome("Preset '\(query)' not found.")
        }
        guard !preset.isBuiltIn else {
            return errorOutcome("Built-in preset '\(preset.name)' cannot be renamed.")
        }
        let oldName = preset.name
        LCProfilePresetStore.shared.renameCustomPreset(id: preset.id, newName: newName)
        return LCAgentToolExecutionOutcome(content: "Renamed preset '\(oldName)' -> '\(newName)' (\(preset.id)).")
    }

    @MainActor
    private static func profileDeletePreset(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("delete_preset is destructive and requires confirm: true.")
        }
        let query = trimmedArg(args, "preset_id")
        guard !query.isEmpty else {
            return errorOutcome("delete_preset requires 'preset_id'.")
        }
        guard let preset = matchPreset(query) else {
            return errorOutcome("Preset '\(query)' not found.")
        }
        guard !preset.isBuiltIn else {
            return errorOutcome("Built-in preset '\(preset.name)' cannot be deleted.")
        }
        LCProfilePresetStore.shared.deleteCustomPreset(id: preset.id)
        return LCAgentToolExecutionOutcome(content: "Deleted custom preset '\(preset.name)' (\(preset.id)).")
    }

    @MainActor
    private static func profileSetDefaultPolicy(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let rawMode = trimmedArg(args, "mode")
        guard let mode = LCGlobalDefaultProfileMode(rawValue: rawMode) else {
            return errorOutcome("Invalid mode '\(rawMode)'. Expected 'off', 'randomCoherentPhone', or 'preset'.")
        }
        let store = LCProfilePresetStore.shared
        let presetQuery = trimmedArg(args, "preset_id")
        if mode == .preset {
            if !presetQuery.isEmpty {
                guard let preset = matchPreset(presetQuery) else {
                    return errorOutcome("Preset '\(presetQuery)' not found.")
                }
                store.globalDefaultPresetId = preset.id
            } else if store.selectedDefaultPreset == nil {
                return errorOutcome("No default preset available; pass 'preset_id'.")
            }
        }
        store.globalDefaultMode = mode
        let detail = mode == .preset ? " (preset: \(store.selectedDefaultPreset?.name ?? store.globalDefaultPresetId))" : ""
        return LCAgentToolExecutionOutcome(content: "Global default container profile policy set to '\(mode.rawValue)'\(detail).")
    }

    @MainActor
    private static func profileApplyDefaultToAll(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard args["confirm"]?.boolValue == true else {
            return errorOutcome("apply_default_to_all is destructive and requires confirm: true.")
        }
        let store = LCProfilePresetStore.shared
        guard store.globalDefaultMode != .off else {
            return errorOutcome("Global default profile policy is 'off'. Set it with set_default_policy first.")
        }

        let model = DataManager.shared.model
        let pool = model.isHiddenAppUnlocked ? (model.apps + model.hiddenApps) : model.apps
        var updated = 0
        var skippedRunning = 0
        var skippedLocked = 0
        var skippedInaccessible = 0

        for app in pool {
            if !model.isHiddenAppUnlocked && app.appInfo.isLocked {
                skippedLocked += 1
                continue
            }
            guard !app.appInfo.is32bit,
                  let bundleId = app.appInfo.bundleIdentifier(),
                  !bundleId.isEmpty else {
                continue
            }
            var touchedApp = false
            for container in app.uiContainers {
                if MultitaskManager.isUsing(container: container.folderName) ||
                    LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil ||
                    model.activeDebugApp === app {
                    skippedRunning += 1
                    continue
                }
                do {
                    let (_, stopAccess) = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
                    defer { stopAccess() }
                    LCProfilePresetStore.applyConfiguredDefault(to: container)
                    let groupId = container.keychainGroupId >= 0
                        ? container.keychainGroupId
                        : LCContainer.allocateKeychainGroupId(excluding: app.uiContainers)
                    container.makeLCContainerInfoPlist(appIdentifier: bundleId, keychainGroupId: groupId)
                    updated += 1
                    touchedApp = true
                } catch {
                    skippedInaccessible += 1
                }
            }
            if touchedApp {
                app.appInfo.containers = app.uiContainers
                app.appInfo.save()
                app.objectWillChange.send()
            }
        }

        var parts = ["Applied default policy '\(store.globalDefaultMode.rawValue)' to \(updated) container(s)."]
        if skippedRunning > 0 { parts.append("Skipped \(skippedRunning) running container(s).") }
        if skippedLocked > 0 { parts.append("Skipped \(skippedLocked) locked app(s) (unlock first).") }
        if skippedInaccessible > 0 { parts.append("Skipped \(skippedInaccessible) inaccessible external container(s).") }
        return LCAgentToolExecutionOutcome(content: parts.joined(separator: " "))
    }

    @MainActor
    private static func profileExportPresetsJSON() -> LCAgentToolExecutionOutcome {
        let store = LCProfilePresetStore.shared
        guard let data = store.exportCustomPresetsJSON(),
              let text = String(data: data, encoding: .utf8) else {
            return errorOutcome("Failed to encode custom presets.")
        }
        let scrubbed = LCAgentKeychain.scrubSecrets(from: text)
        if scrubbed.utf8.count > maxInlinePresetsJSONBytes {
            do {
                let dir = exportsDirectoryURL()
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let fileURL = dir.appendingPathComponent("profile-presets-\(Int(Date().timeIntervalSince1970)).json")
                try data.write(to: fileURL, options: .atomic)
                return LCAgentToolExecutionOutcome(
                    content: "Exported \(store.customPresets.count) custom preset(s) to \(fileURL.path) (\(formatBytes(Int64(data.count))); too large to return inline)."
                )
            } catch {
                return errorOutcome("Failed to write presets export: \(error.localizedDescription)")
            }
        }
        return LCAgentToolExecutionOutcome(content: scrubbed)
    }

    @MainActor
    private static func profileImportPresetsJSON(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let raw = trimmedArg(args, "presets_json")
        guard !raw.isEmpty, let data = raw.data(using: .utf8) else {
            return errorOutcome("import_presets_json requires 'presets_json' (JSON array of presets).")
        }
        let replaceExisting = args["replace_existing"]?.boolValue ?? false
        if replaceExisting && args["confirm"]?.boolValue != true {
            return errorOutcome("import_presets_json with replace_existing: true overwrites all existing custom presets and requires confirm: true.")
        }
        do {
            // Validate before deleting existing presets when replacing.
            _ = try JSONDecoder().decode([LCProfilePreset].self, from: data)
            let store = LCProfilePresetStore.shared
            let removedCount: Int
            if replaceExisting {
                let existingIDs = store.customPresets.map(\.id)
                removedCount = existingIDs.count
                for id in existingIDs {
                    store.deleteCustomPreset(id: id)
                }
            } else {
                removedCount = 0
            }
            let imported = try store.importCustomPresetsJSON(data)
            let note = replaceExisting ? " (replaced \(removedCount) existing preset(s))" : ""
            return LCAgentToolExecutionOutcome(content: "Imported \(imported) custom preset(s)\(note). Total custom presets: \(store.customPresets.count).")
        } catch {
            return errorOutcome("Failed to import presets JSON: \(error.localizedDescription)")
        }
    }

    @MainActor
    private static func applyCurrentDeviceProfileValues(to container: LCContainer) {
        container.spoofIdentifierForVendor = true
        container.spoofedIdentifier = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        container.spoofDeviceName = UIDevice.current.name
        container.spoofDeviceModel = UIDevice.current.model
        container.spoofSystemName = UIDevice.current.systemName
        container.spoofSystemVersion = UIDevice.current.systemVersion
        container.spoofLocaleIdentifier = Locale.current.identifier
        container.spoofTimeZoneIdentifier = TimeZone.current.identifier
        container.spoofBatteryLevel = 0.85
        container.spoofBatteryState = UIDevice.BatteryState.charging.rawValue
        container.spoofLowPowerModeEnabled = false
        container.spoofSubscriberIdentifier = ""
        container.spoofSubscriberCarrierTokenBase64 = ""
        container.spoofSubscriberSIMInsertedEnabled = false
        container.spoofSubscriberSIMInserted = false
        container.spoofRadioAccessTechnology = ""
        let machine = LCProfileLeakAnalyzer.currentHostMachine()
        container.spoofHardwareModel = machine
        container.spoofDeviceVariantId = LCDeviceModelSpec.find(hwMachine: machine)?.variantId ?? ""
        container.spoofHostName = currentSysctlString("kern.hostname")
        container.spoofBoardModel = currentSysctlString("hw.model")
        container.spoofKernelVersion = currentSysctlString("kern.version")
        container.spoofBootTime = Int64(Date().timeIntervalSince1970 - ProcessInfo.processInfo.systemUptime)
        container.spoofCPUType = Int(currentSysctlInt64("hw.cputype"))
        container.spoofCPUSubtype = Int(currentSysctlInt64("hw.cpusubtype"))
        container.spoofProcessorCount = ProcessInfo.processInfo.processorCount
        container.spoofPhysicalMemory = Int64(ProcessInfo.processInfo.physicalMemory)
        container.spoofThermalState = ProcessInfo.processInfo.thermalState.rawValue
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let screen = scene.screen
            container.spoofScreenWidth = screen.nativeBounds.width
            container.spoofScreenHeight = screen.nativeBounds.height
            container.spoofScreenScale = screen.scale
            container.spoofScreenNativeScale = screen.nativeScale
            container.spoofMaximumFramesPerSecond = screen.maximumFramesPerSecond
            container.spoofScreenBrightness = screen.brightness
            let traits = scene.traitCollection
            container.spoofUserInterfaceStyle = traits.userInterfaceStyle.rawValue
            container.spoofAccessibilityContrast = traits.accessibilityContrast.rawValue
            container.spoofDisplayGamut = traits.displayGamut.rawValue
            container.spoofHorizontalSizeClass = traits.horizontalSizeClass.rawValue
            container.spoofVerticalSizeClass = traits.verticalSizeClass.rawValue
            container.spoofPreferredContentSizeCategory = traits.preferredContentSizeCategory.rawValue
            if let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first {
                container.spoofSafeAreaTop = window.safeAreaInsets.top
                container.spoofSafeAreaLeft = window.safeAreaInsets.left
                container.spoofSafeAreaBottom = window.safeAreaInsets.bottom
                container.spoofSafeAreaRight = window.safeAreaInsets.right
            }
        }
        if let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey]) {
            container.spoofStorageTotalCapacity = Int64(values.volumeTotalCapacity ?? Int(container.spoofStorageTotalCapacity))
            container.spoofStorageAvailableCapacity = Int64(values.volumeAvailableCapacity ?? Int(container.spoofStorageAvailableCapacity))
        }
        if let gpu = MTLCreateSystemDefaultDevice() {
            container.spoofGPUName = gpu.name
            container.spoofGPUWorkingSetSize = Int64(clamping: gpu.recommendedMaxWorkingSetSize)
        }
        let audio = AVAudioSession.sharedInstance()
        container.spoofAudioOutputVolume = Double(audio.outputVolume)
        container.spoofAudioSampleRate = audio.sampleRate
        container.spoofAudioOutputLatency = audio.outputLatency
        container.spoofAudioInputLatency = audio.inputLatency
        container.spoofAudioOtherPlaying = audio.isOtherAudioPlaying
        container.spoofAudioOutputChannels = audio.outputNumberOfChannels
        container.spoofAudioInputChannels = audio.inputNumberOfChannels
    }

    private static func currentSysctlString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var value = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return "" }
        return String(decoding: value.prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    private static func currentSysctlInt64(_ name: String) -> Int64 {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        if sysctlbyname(name, &value, &size, nil, 0) == 0 { return value }
        var value32: Int32 = 0
        size = MemoryLayout<Int32>.size
        if sysctlbyname(name, &value32, &size, nil, 0) == 0 { return Int64(value32) }
        return 0
    }

    @MainActor
    static func persistContainerProfile(app: LCAppModel, container: LCContainer) throws {
        guard let bundleId = app.appInfo.bundleIdentifier(), !bundleId.isEmpty else {
            throw "App bundle identifier is missing."
        }
        let groupId = container.keychainGroupId >= 0
            ? container.keychainGroupId
            : LCContainer.allocateKeychainGroupId(excluding: app.uiContainers)
        container.makeLCContainerInfoPlist(appIdentifier: bundleId, keychainGroupId: groupId)
        app.appInfo.containers = app.uiContainers
        app.appInfo.save()
        app.objectWillChange.send()
    }

    @MainActor
    private static func formatAuditReport(_ report: LCProfileAuditReport, container: LCContainer) -> String {
        var lines = [
            "Audit for '\(container.name)' [\(container.folderName)]: \(report.status.title)",
            "- realHostMachine: \(report.realHostMachine)",
            "- matchedSpec: \(report.matchedSpec.map { "\($0.marketingName) (\($0.variantId))" } ?? "none")",
            "- hasAutoFixableIssues: \(report.hasAutoFixableIssues)"
        ]
        if let t = report.telemetry {
            lines.append("- telemetry interceptions: hw=\(t.hardwareInterceptions), net=\(t.networkInterceptions), webkit=\(t.webkitInterceptions)")
        }
        if report.findings.isEmpty {
            lines.append("Findings: none.")
        } else {
            lines.append("Findings (\(report.findings.count)):")
            for f in report.findings.sorted(by: { $0.severity > $1.severity }) {
                let fix = f.isAutoFixable ? " [auto-fixable]" : ""
                lines.append("  - [\(f.severity.badgeText)] (\(f.vector.rawValue)) \(f.title)\(fix): \(f.detail)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func matchHardwareSpec(_ query: String) -> LCDeviceModelSpec? {
        let all = LCDeviceModelSpec.all
        if let hit = all.first(where: { $0.variantId.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        if let hit = all.first(where: { $0.hwMachine.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        if let hit = all.first(where: { $0.marketingName.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        return all.first {
            $0.marketingName.localizedCaseInsensitiveContains(query) ||
            $0.variantId.localizedCaseInsensitiveContains(query) ||
            $0.hwMachine.localizedCaseInsensitiveContains(query)
        }
    }

    @MainActor
    private static func matchPreset(_ query: String) -> LCProfilePreset? {
        let all = LCProfilePresetStore.shared.allPresets
        if let hit = all.first(where: { $0.id.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        if let hit = all.first(where: { $0.name.caseInsensitiveCompare(query) == .orderedSame }) { return hit }
        return all.first {
            $0.name.localizedCaseInsensitiveContains(query) || $0.id.localizedCaseInsensitiveContains(query)
        }
    }
}
