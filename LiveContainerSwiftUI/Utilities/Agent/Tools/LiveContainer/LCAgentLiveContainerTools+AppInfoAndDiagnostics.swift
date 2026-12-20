//
//  LCAgentLiveContainerTools+AppInfoAndDiagnostics.swift
//  LiveContainerSwiftUI
//
//  Installed app inspection (`app_get_details`) and system/certificate/storage diagnostics (`livecontainer_diagnostics`).
//

import Foundation
import os

extension LCAgentLiveContainerTools {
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
            let url: URL?
            let accessError: String?
            let stopAccess: @Sendable () -> Void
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
        let installedSourceVersion: String?
        let installedSourceBuildVersion: String?
        let ignoredUpdateVersion: String?
        let updateAvailable: String?
        let availableVersionsCount: Int
        let supportedLanguages: [String]
        let hasOriginalMetadataBackup: Bool
        let installationDate: Date?
        let lastLaunched: Date?
        let autoCleanTotalBytesSaved: Int64
        let autoClean7dBytesSaved: Int64
        let autoClean30dBytesSaved: Int64
        let urlSchemes: [String]
        let extensions: [String]
        let settingsLines: [String]
        let containers: [ContainerSnap]
    }

    static func executeAppGetDetails(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide either 'bundle_id' or 'name' to inspect an installed app.")
        }

        await AltStoreSourcesViewModel.shared.ensureSourcesLoaded(refreshIfNeeded: false)

        let snapshotResult: ToolResolution<AppDetailsSnapshot> = await MainActor.run {
            let model = DataManager.shared.model
            guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                return .failure(appNotFoundOutcome(model: model, bundleId: bundleId, name: name))
            }

            let info = app.appInfo
            if let bp = info.bundlePath(), !bp.isEmpty, FileManager.default.fileExists(atPath: bp) {
                try? app.loadSupportedLanguages()
            }
            let supportedLanguages = (app.supportedLanguages ?? []).sorted()
            let hasOriginalBackup = info.hasOriginalMetadataBackup()

            let runningInMultitask = app.uiContainers.contains { MultitaskManager.isUsing(container: $0.folderName) }
            let schemes = (info.urlSchemes() as? [String]) ?? []
            let extensions = info.appExtensionNames()
            let defaultFolder = app.uiDefaultDataFolder ?? info.dataUUID
            let selectedFolder = app.uiSelectedContainer?.folderName

            let containers: [AppDetailsSnapshot.ContainerSnap] = app.uiContainers.map { c in
                let resolvedURL: URL?
                let accessError: String?
                let stopAccess: @Sendable () -> Void
                do {
                    let access = try resolveAccessibleContainerURL(c)
                    resolvedURL = access.url
                    accessError = nil
                    stopAccess = access.stopAccess
                    if c.storageBookMark != nil && c.keychainGroupId == -1 {
                        c.reloadInfoPlist()
                    }
                } catch {
                    resolvedURL = nil
                    accessError = error.localizedDescription
                    stopAccess = {}
                }
                return AppDetailsSnapshot.ContainerSnap(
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
                    url: resolvedURL,
                    accessError: accessError,
                    stopAccess: stopAccess
                )
            }

            let jitScriptSummary: String
            if let script = app.jitLaunchScriptJs, !script.isEmpty {
                jitScriptSummary = "set (\(script.count) chars)"
            } else {
                jitScriptSummary = "(none)"
            }

            let settingsLines: [String] = [
                "  - module_folder: \(app.uiModuleFolder ?? "(none)")",
                "  - dont_inject_module_loader: \(app.uiDontInjectModuleLoader)",
                "  - dont_load_module_loader: \(app.uiDontLoadModuleLoader)",
                "  - export_module_symbols_globally: \(app.uiExportModuleSymbolsGlobally)",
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
                "  - jit_launch_script_js: \(jitScriptSummary)",
                "  - helper_processes_support: \(app.uiHelperProcessesSupport)",
                "  - classic_mode: \(app.uiClassicMode)",
                "  - selected_32bit_emulator: \(app.uiSelected32BitEmulator.isEmpty ? "(none)" : app.uiSelected32BitEmulator)",
                "  - debug_mode_enabled: \(app.uiDebugModeEnabled)",
                "  - auto_clean_cache_on_launch: \(app.uiAutoCleanCacheOnLaunch)",
                "  - remark: \(app.uiRemark.isEmpty ? "(none)" : app.uiRemark)"
            ]

            let rawSource: String? = info.sourceURL
            let cleanSource = (rawSource?.isEmpty == false) ? rawSource : nil
            let cleanInstalledSourceVer = (info.installedSourceVersion?.isEmpty == false) ? info.installedSourceVersion : nil
            let cleanInstalledSourceBuild = (info.installedSourceBuildVersion?.isEmpty == false) ? info.installedSourceBuildVersion : nil
            let cleanIgnoredUpdate = (info.ignoredUpdateVersion?.isEmpty == false) ? info.ignoredUpdateVersion : nil

            let sourcesVM = AltStoreSourcesViewModel.shared
            let updateCandidate = sourcesVM.updateCandidate(for: app)
            let updateAvailable = updateCandidate.map { "\($0.latestDisplayVersion) (from \($0.sourceName))" }
            let availableVersionsCount = sourcesVM.availableVersionCount(forBundleId: app.bundleIdentifier)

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
                installedSourceVersion: cleanInstalledSourceVer,
                installedSourceBuildVersion: cleanInstalledSourceBuild,
                ignoredUpdateVersion: cleanIgnoredUpdate,
                updateAvailable: updateAvailable,
                availableVersionsCount: availableVersionsCount,
                supportedLanguages: supportedLanguages,
                hasOriginalMetadataBackup: hasOriginalBackup,
                installationDate: info.installationDate,
                lastLaunched: info.lastLaunched,
                autoCleanTotalBytesSaved: info.autoCleanTotalBytesSaved,
                autoClean7dBytesSaved: info.autoCleanBytesSaved(inLastDays: 7),
                autoClean30dBytesSaved: info.autoCleanBytesSaved(inLastDays: 30),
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
        defer {
            for c in snap.containers {
                c.stopAccess()
            }
        }

        let storageReport: (bundleBytes: Int64, dataBytes: Int64, cacheBytes: Int64, perContainerBytes: [String: (total: Int64, cache: Int64)]) =
            await Task.detached(priority: .userInitiated) {
                let targets = snap.containers.compactMap { c -> LCAppContainerTarget? in
                    guard let url = c.url else { return nil }
                    return LCAppContainerTarget(url: url, needsSecurityScope: false)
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
                    guard let url = c.url else { continue }
                    let cTotal = (try? lcCalculateItemSize(at: url)) ?? 0
                    let cCache = ((try? lcCalculateItemSize(at: url.appendingPathComponent("Library/Caches", isDirectory: true))) ?? 0)
                        + ((try? lcCalculateItemSize(at: url.appendingPathComponent("tmp", isDirectory: true))) ?? 0)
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
            "- has_original_metadata_backup: \(snap.hasOriginalMetadataBackup)",
            "- storage: total=\(formatBytes(storageReport.bundleBytes + storageReport.dataBytes)) (bundle=\(formatBytes(storageReport.bundleBytes)), data=\(formatBytes(storageReport.dataBytes)), clearable_cache_tmp=\(formatBytes(storageReport.cacheBytes)))",
            "- dates: installed=\(formatDate(snap.installationDate)), lastLaunched=\(formatDate(snap.lastLaunched))",
            "- auto_clean_saved: total=\(formatBytes(snap.autoCleanTotalBytesSaved)), 7d=\(formatBytes(snap.autoClean7dBytesSaved)), 30d=\(formatBytes(snap.autoClean30dBytesSaved))",
            "- updateAvailable: \(snap.updateAvailable ?? "none") | availableVersionsCount: \(snap.availableVersionsCount)"
        ]
        if let src = snap.sourceURL {
            lines.append("- source_url: \(src)")
        }
        if let srcVer = snap.installedSourceVersion {
            lines.append("- installedSourceVersion: \(srcVer)")
        }
        if let srcBuild = snap.installedSourceBuildVersion {
            lines.append("- installedSourceBuildVersion: \(srcBuild)")
        }
        if let ignored = snap.ignoredUpdateVersion {
            lines.append("- ignoredUpdateVersion: \(ignored)")
        }
        lines.append("- supported_languages (\(snap.supportedLanguages.count)): \(snap.supportedLanguages.isEmpty ? "(none)" : snap.supportedLanguages.joined(separator: ", "))")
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
                let badgeStr = badges.isEmpty ? "" : " [\(badges.joined(separator: ", "))]"
                if let err = c.accessError {
                    lines.append("  - \(c.name) | folder=\(c.folderName) | keychainGroup=\(c.keychainGroupId) | size=unavailable (\(err))\(badgeStr)")
                } else {
                    let sizes = storageReport.perContainerBytes[c.folderName] ?? (0, 0)
                    lines.append("  - \(c.name) | folder=\(c.folderName) | keychainGroup=\(c.keychainGroupId) | size=\(formatBytes(sizes.total)) (cache=\(formatBytes(sizes.cache)))\(badgeStr)")
                }
            }
        }

        lines.append("- settings:")
        lines.append(contentsOf: snap.settingsLines)

        if let bundlePath = snap.bundlePath, !bundlePath.isEmpty,
           let selectedContainer = snap.containers.first(where: { $0.isSelected }) ?? snap.containers.first,
           let containerURL = selectedContainer.url {
            let prefLines = await MainActor.run {
                readGuestSettingsBundleLines(
                    bundlePath: bundlePath,
                    bundleId: snap.bundleId,
                    containerURL: containerURL
                )
            }
            if !prefLines.isEmpty {
                lines.append("- settings_bundle_preferences (container=\(selectedContainer.name) [\(selectedContainer.folderName)]):")
                lines.append(contentsOf: prefLines)
            }
        }

        return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))
    }

    // MARK: - 18. livecontainer_diagnostics

    @MainActor
    static func executeDiagnostics(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let validateCert = args["validate_cert"]?.boolValue ?? false
        let testJITLess = args["test_jitless"]?.boolValue ?? false
        let includeEntitlements = args["include_entitlements"]?.boolValue ?? false
        let includeStorage = args["include_storage"]?.boolValue ?? true

        let model = DataManager.shared.model
        let versionInfo = LCUtils.getVersionInfo() ?? "unknown"
        let hostBundleId = Bundle.main.bundleIdentifier ?? "unknown"
        let storeName = LCUtils.getStoreName()
        let appScheme = LCUtils.appUrlScheme() ?? "unknown"
        let appGroupID = LCSharedUtils.appGroupID() ?? "(none)"
        let appGroupAccessible = LCSharedUtils.appGroupPath() != nil
        let teamId = LCSharedUtils.teamIdentifier() ?? "(none)"
        let jitLessConfigured = LCSharedUtils.isJITLessConfigured()
        let hasCertData = LCUtils.certificateData() != nil
        let hasCertPassword = LCSharedUtils.certificatePassword() != nil
        let certLastUpdated = LCUtils.appGroupUserDefault.object(forKey: "LCCertificateUpdateDate") as? Date
        let txmRequired = LCUtils.isTXMScriptRequired()
        let activeJITEnabler = JITEnablerType.resolved(from: LCUtils.appGroupUserDefault)
        let builtInJITState: String = {
            switch LCBuiltInJITService.shared.state {
            case .idle: return "idle"
            case .connecting(let msg): return "connecting(\(msg))"
            case .attaching(let msg): return "attaching(\(msg))"
            case .active(let pid, let bid, let name, let mode): return "active(\(name)/\(bid), pid=\(pid), mode=\(mode))"
            case .failed(let reason): return "failed(\(reason))"
            }
        }()
        let lc2Installed = LCUtils.isAppSchemeInstalled("livecontainer2")
        let lc3Installed = LCUtils.isAppSchemeInstalled("livecontainer3")
        let multitaskModeRaw = LCUtils.appGroupUserDefault.integer(forKey: "LCMultitaskMode")
        let multitaskModeStr = (MultitaskMode(rawValue: multitaskModeRaw) ?? .virtualWindow) == .nativeWindow
            ? "nativeWindow"
            : "virtualWindow"
        let launchInMultitaskDefault = UserDefaults.standard.bool(forKey: "LCLaunchInMultitaskMode")
        let dockManager = MultitaskDockManager.shared
        let virtualApps = dockManager.apps.filter { $0.view != nil }
        let virtualUUIDs = Set(virtualApps.map(\.appUUID))
        let virtualCount = virtualApps.count
        let nativeCount = MultitaskWindowManager.appDict.values.filter { !virtualUUIDs.contains($0.dataUUID) }.count
        let isMultitasking = MultitaskManager.isMultitasking()
        let activeDownloads = LCDownloadManager.shared.activeCount

        var multitaskLine = "- multitask: mode=\(multitaskModeStr), default_launch_multitask=\(launchInMultitaskDefault), is_multitasking=\(isMultitasking), virtual_windows=\(virtualCount), native_windows=\(nativeCount)"
        if virtualCount == 0 && isMultitasking {
            multitaskLine += " (dock may be disabled or in nativeWindow mode; windowHostingView subviews=\(dockManager.windowHostingView.subviews.count))"
        }

        var lines: [String] = [
            "LiveContainer Diagnostics:",
            "- version: \(versionInfo)",
            "- host_bundle_id: \(hostBundleId) | scheme: \(appScheme) | instance: \(model.multiLCStatus == 2 ? "secondary" : "primary")",
            "- installed_schemes: livecontainer2=\(lc2Installed), livecontainer3=\(lc3Installed)",
            "- store: \(storeName) | team_id: \(teamId) | app_group: \(appGroupID) | app_group_accessible=\(appGroupAccessible)",
            "- signing_jitless: configured=\(jitLessConfigured), has_cert_data=\(hasCertData), has_cert_password=\(hasCertPassword), cert_last_updated=\(certLastUpdated.map { formatDate($0) } ?? "unknown"), txm_script_required=\(txmRequired)",
            "- jit: enabler=\(activeJITEnabler.displayName) (\(activeJITEnabler.rawValue)), builtin_state=\(builtInJITState)",
            multitaskLine,
            "- apps: visible=\(model.apps.count), hidden=\(model.hiddenApps.count) (unlocked=\(model.isHiddenAppUnlocked)), arm32_emulators=\(model.arm32EmuApps.count)",
            "- modules: folders=\(model.moduleFolderNames.count) | active_downloads=\(activeDownloads)",
            "- debug_studio: \(model.activeDebugApp.map { "\($0.displayName) (\($0.bundleIdentifier))" } ?? "closed")"
        ]

        if validateCert {
            if !hasCertData {
                lines.append("- certificate_validation: SKIPPED (no certificate data imported)")
            } else {
                progressHandler?("Running diagnostics…", "Validating signing certificate…")
                let (status, expDate, ou, certErr): (Int32, Date?, String?, String?) = await Self.runCallbackWithTimeout(
                    seconds: 15,
                    fallback: { reason in (Int32(2), nil, nil, reason) }
                ) { finish in
                    LCUtils.validateCertificate { status, date, orgUnit, error in
                        finish((status, date, orgUnit, error))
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
        }

        if testJITLess {
            if !hasCertData {
                lines.append("- jitless_test: SKIPPED (no certificate data imported)")
            } else {
                progressHandler?("Running diagnostics…", "Testing JIT-less signing setup…")
                let (ok, errMsg): (Bool, String?) = await Self.runCallbackWithTimeout(
                    seconds: 20,
                    fallback: { reason in (false, reason) }
                ) { finish in
                    LCUtils.validateJITLessSetup { success, error in
                        finish((success, error?.localizedDescription))
                    }
                }
                if ok {
                    lines.append("- jitless_test: PASS")
                } else {
                    lines.append("- jitless_test: FAIL (\(errMsg ?? "unknown error"))")
                }
            }
        }

        if includeEntitlements {
            let hostExecPath = Bundle.main.executablePath
            let liveProcessExecPath = Bundle.main.builtInPlugInsURL?
                .appendingPathComponent("LiveProcess.appex/LiveProcess").path
            let (hostXML, lpXML): (String, String) = await Task.detached(priority: .userInitiated) {
                let host: String
                if let hostExecPath, let xml = getExecutableEntitlementXML(hostExecPath), !xml.isEmpty {
                    host = xml
                } else {
                    host = "(unavailable)"
                }
                let lp: String
                if let liveProcessExecPath, FileManager.default.fileExists(atPath: liveProcessExecPath) {
                    if let xml = getExecutableEntitlementXML(liveProcessExecPath), !xml.isEmpty {
                        lp = xml
                    } else {
                        lp = "(unavailable)"
                    }
                } else {
                    lp = "(LiveProcess.appex not installed)"
                }
                return (host, lp)
            }.value
            lines.append("")
            lines.append("Host Entitlements:")
            lines.append(hostXML)
            lines.append("")
            lines.append("LiveProcess.appex Entitlements:")
            lines.append(lpXML)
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
                lines.append("- modules: \(formatBytes(breakdown.modulesSize))")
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

    private final class OnceContinuationBox<Result: Sendable>: @unchecked Sendable {
        private struct State: Sendable {
            var finished = false
            var continuation: CheckedContinuation<Result, Never>?
            var timeoutTask: Task<Void, Never>?
            var pendingResult: Result?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func attach(_ continuation: CheckedContinuation<Result, Never>) -> Bool {
            let immediate: Result? = state.withLock { s in
                if s.finished {
                    let pending = s.pendingResult
                    s.pendingResult = nil
                    return pending
                }
                s.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
                return false
            }
            return true
        }

        func setTimeoutTask(_ task: Task<Void, Never>) {
            let shouldCancel = state.withLock { s -> Bool in
                if s.finished {
                    return true
                }
                s.timeoutTask = task
                return false
            }
            if shouldCancel {
                task.cancel()
            }
        }

        func finish(_ value: Result) {
            let (cont, timer): (CheckedContinuation<Result, Never>?, Task<Void, Never>?) = state.withLock { s in
                if s.finished {
                    return (nil, nil)
                }
                s.finished = true
                let t = s.timeoutTask
                s.timeoutTask = nil
                if let c = s.continuation {
                    s.continuation = nil
                    return (c, t)
                }
                s.pendingResult = value
                return (nil, t)
            }
            timer?.cancel()
            cont?.resume(returning: value)
        }
    }

    @MainActor
    private static func runCallbackWithTimeout<Result: Sendable>(
        seconds: Int,
        fallback: @escaping @Sendable (String) -> Result,
        start: @escaping @MainActor (@escaping @Sendable (Result) -> Void) -> Void
    ) async -> Result {
        let box = OnceContinuationBox<Result>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard box.attach(continuation) else { return }
                let timer = Task.detached {
                    try? await Task.sleep(for: .seconds(seconds))
                    box.finish(fallback("Timed out after \(seconds)s."))
                }
                box.setTimeoutTask(timer)
                start { value in
                    box.finish(value)
                }
            }
        } onCancel: {
            box.finish(fallback("Cancelled."))
        }
    }

    static func orientationLockName(_ value: LCOrientationLock) -> String {
        switch value {
        case .Disabled: return "disabled"
        case .Landscape: return "landscape"
        case .Portrait: return "portrait"
        @unknown default: return "unknown(\(value.rawValue))"
        }
    }

    static func multitaskSpecifiedName(_ value: MultitaskSpecified) -> String {
        switch value {
        case .default: return "default"
        case .no: return "no"
        case .yes: return "yes"
        @unknown default: return "unknown(\(value.rawValue))"
        }
    }
}
