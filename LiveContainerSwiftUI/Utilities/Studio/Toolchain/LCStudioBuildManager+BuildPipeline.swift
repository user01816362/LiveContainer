//
//  LCStudioBuildManager+BuildPipeline.swift
//  LiveContainerSwiftUI
//
//  Build, install, and launch pipeline, cancellation, module/app installation,
//  and scoped cache inspection & cleanup for `LCStudioBuildManager`.
//

import Foundation

extension LCStudioBuildManager {
    // MARK: - Build, Install & Launch Pipeline

    func build(
        projectId: String,
        launchMode: LCStudioLaunchMode = .buildOnly
    ) async -> LCStudioBuildResult {
        await performBuild(projectId: projectId, launchMode: launchMode, optimizationOverride: nil)
    }

    func cancelBuild() {
        guard isBuilding else { return }
        buildStatus = "Cancelling build…"
        activeBuildTask?.cancel()
    }

    func performBuild(
        projectId: String,
        launchMode: LCStudioLaunchMode,
        optimizationOverride: String? = nil,
        clean: Bool = false,
        maxCompileJobsOverride: Int? = nil,
        attachDebug: Bool = true,
        showFloatingOverlay: Bool = true
    ) async -> LCStudioBuildResult {
        let startTime = Date()
        guard !isBuilding else {
            return LCStudioBuildResult(
                projectId: projectId,
                succeeded: false,
                durationSeconds: 0,
                backendUsed: "Studio Build Manager",
                sdkVersion: LCSDKManager.shared.defaultSDKVersion,
                minimumIOSVersion: "17.0",
                diagnostics: [LCStudioDiagnostic(severity: .error, message: LCStudioBuildError.buildAlreadyInProgress.localizedDescription)],
                rawLog: LCStudioBuildError.buildAlreadyInProgress.localizedDescription
            )
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            let msg = LCStudioBuildError.projectNotFound(projectId).localizedDescription
            return LCStudioBuildResult(
                projectId: projectId,
                succeeded: false,
                durationSeconds: 0,
                backendUsed: "Studio Build Manager",
                sdkVersion: LCSDKManager.shared.defaultSDKVersion,
                minimumIOSVersion: "17.0",
                diagnostics: [LCStudioDiagnostic(severity: .error, message: msg)],
                rawLog: msg
            )
        }

        isBuilding = true
        LCLiveDiagnosticsEngine.shared.cancelDeepChecksForBuild()
        currentPhaseProgress = 0.02
        let task = Task<LCStudioBuildResult, Never> { @MainActor [self] in
            let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
            var settings = self.loadSettings(for: projectId)
            var effectiveSettings = settings
            if let optimizationOverride, !optimizationOverride.isEmpty {
                effectiveSettings.optimizationLevel = optimizationOverride
            }

            if effectiveSettings.targetType.isLinuxRuntimeTarget {
                self.buildStatus = "Running \(project.name) in Linux OS…"
                let linuxResult = await LCLinuxProjectRunner.runProject(
                    project: project,
                    projectDir: projectDir,
                    settings: effectiveSettings,
                    onProgress: { fraction, status in
                        guard self.isBuilding else { return }
                        self.currentPhaseProgress = max(0, min(0.95, fraction))
                        if !status.isEmpty {
                            self.buildStatus = status
                        }
                    }
                )
                self.lastBuildByProject[projectId] = linuxResult
                self.recordBuildHistory(linuxResult)
                self.currentPhaseProgress = linuxResult.succeeded ? 1.0 : 0
                self.buildStatus = linuxResult.summaryText
                LCLiveDiagnosticsEngine.shared.clearAllStaleFlags()
                return linuxResult
            }

            let resolvedSDK = LCSDKManager.shared.resolveSDK(version: effectiveSettings.sdkVersion)
            self.refreshToolchainAvailability()

            let prefs = LCBuilderGlobalPreferences.shared
            let effectiveLowMem = prefs.shouldUseLowMemoryMode(projectLowMemoryMode: effectiveSettings.lowMemoryMode)
            let jobsOverride = maxCompileJobsOverride ?? (effectiveSettings.maxCompileJobs > 0 ? effectiveSettings.maxCompileJobs : nil)
            let effectiveJobs = prefs.resolvedCompileJobs(
                projectOverride: jobsOverride,
                projectLowMemoryMode: effectiveSettings.lowMemoryMode
            )

            let customToolchainTrimmed = prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let (adapter, customLocalPath, customRemoteURL) = self.selectAdapter(
                for: effectiveSettings,
                resolvedSDK: resolvedSDK,
                customToolchainURL: customToolchainTrimmed
            )
            let compileOptions = LCStudioCompileOptions(
                clean: clean,
                maxCompileJobsOverride: jobsOverride,
                lowMemoryMode: effectiveLowMem,
                effectiveCompileJobs: effectiveJobs,
                customToolchainPath: customLocalPath,
                customRemoteURL: customRemoteURL,
                onProgress: { [weak self] fraction, status in
                    guard let manager = self else { return }
                    Task { @MainActor [weak manager] in
                        guard let manager, manager.isBuilding else { return }
                        manager.currentPhaseProgress = max(0, min(0.92, fraction))
                        if !status.isEmpty {
                            manager.buildStatus = status
                        }
                    }
                }
            )

            self.buildStatus = "Compiling \(project.name) with \(adapter.name)…"

            var wasCancelled = false
            var buildResult: LCStudioBuildResult
            do {
                try Task.checkCancellation()
                buildResult = try await adapter.compile(
                    project: project,
                    projectDir: projectDir,
                    settings: effectiveSettings,
                    sdk: resolvedSDK,
                    options: compileOptions
                )
            } catch is CancellationError {
                wasCancelled = true
                buildResult = LCStudioBuildResult(
                    projectId: projectId,
                    succeeded: false,
                    durationSeconds: Date().timeIntervalSince(startTime),
                    backendUsed: adapter.name,
                    sdkVersion: resolvedSDK?.version ?? effectiveSettings.sdkVersion,
                    minimumIOSVersion: effectiveSettings.minimumIOSVersion,
                    diagnostics: [LCStudioDiagnostic(severity: .note, message: "Build cancelled by user.")],
                    rawLog: "Build cancelled by user."
                )
            } catch {
                let errText = LCAgentKeychain.scrubSecrets(from: error.localizedDescription)
                var diags = LCDiagnosticsParser.parse(errText, projectRootPath: projectDir.path)
                if diags.isEmpty {
                    diags = [LCStudioDiagnostic(severity: .error, message: errText)]
                }
                buildResult = LCStudioBuildResult(
                    projectId: projectId,
                    succeeded: false,
                    durationSeconds: Date().timeIntervalSince(startTime),
                    backendUsed: adapter.name,
                    sdkVersion: resolvedSDK?.version ?? effectiveSettings.sdkVersion,
                    minimumIOSVersion: effectiveSettings.minimumIOSVersion,
                    diagnostics: diags,
                    rawLog: errText
                )
            }

            if !wasCancelled && Task.isCancelled {
                wasCancelled = true
                buildResult = LCStudioBuildResult(
                    projectId: projectId,
                    succeeded: false,
                    durationSeconds: Date().timeIntervalSince(startTime),
                    backendUsed: adapter.name,
                    sdkVersion: resolvedSDK?.version ?? effectiveSettings.sdkVersion,
                    minimumIOSVersion: effectiveSettings.minimumIOSVersion,
                    diagnostics: [LCStudioDiagnostic(severity: .note, message: "Build cancelled by user.")],
                    rawLog: "Build cancelled by user."
                )
            }

            // Post-build actions on success
            if buildResult.succeeded && !wasCancelled {
                settings.buildNumber = max(1, settings.buildNumber) + 1
                self.saveSettings(settings, for: projectId)

                if effectiveSettings.targetType == .moduleDylib, let dylibPath = buildResult.outputDylibPath {
                    if prefs.autoInstallBuiltModules {
                        self.currentPhaseProgress = 0.94
                        buildResult = await self.installCompiledModuleDylib(
                            dylibPath: dylibPath,
                            priorResult: buildResult
                        )
                    }
                } else if effectiveSettings.targetType == .app,
                          let appPath = buildResult.outputAppPath,
                          (launchMode == .installOnly || launchMode == .installAndStage || launchMode == .installAndMultitask || launchMode == .installAndDebugStudio) {
                    self.currentPhaseProgress = 0.94
                    buildResult = await self.installAndLaunchCompiledApp(
                        appPath: appPath,
                        project: project,
                        launchMode: launchMode,
                        attachDebug: attachDebug,
                        showFloatingOverlay: showFloatingOverlay,
                        priorResult: buildResult
                    )
                }
            }

            self.lastBuildByProject[projectId] = buildResult
            self.recordBuildHistory(buildResult)
            self.currentPhaseProgress = wasCancelled ? 0 : (buildResult.succeeded ? 1.0 : 0)
            self.buildStatus = wasCancelled ? "Build cancelled" : buildResult.summaryText
            LCLiveDiagnosticsEngine.shared.clearAllStaleFlags()
            return buildResult
        }

        activeBuildTask = task
        defer {
            activeBuildTask = nil
            isBuilding = false
        }

        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func selectAdapter(
        for settings: LCStudioBuildSettings,
        resolvedSDK: LCInstalledSDK?,
        customToolchainURL: String
    ) -> (adapter: any LCStudioCompilerAdapter, customLocalPath: String?, customRemoteURL: String?) {
        switch settings.preferredBackend {
        case .onDevice:
            return (LCOnDeviceToolchainAdapter(), nil, nil)
        case .remoteBuilder:
            return (LCRemoteBuilderAdapter(), nil, nil)
        case .custom:
            let lower = customToolchainURL.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
                return (LCRemoteBuilderAdapter(), nil, customToolchainURL)
            }
            if !customToolchainURL.isEmpty {
                return (LCOnDeviceToolchainAdapter(), customToolchainURL, nil)
            }
            return (LCRemoteBuilderAdapter(), nil, nil)
        case .auto:
            if toolchainAvailability.onDeviceFrameworkPresent && resolvedSDK != nil {
                return (LCOnDeviceToolchainAdapter(), nil, nil)
            }
            if !settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (LCRemoteBuilderAdapter(), nil, nil)
            }
            return (LCOnDeviceToolchainAdapter(), nil, nil)
        }
    }

    private func installCompiledModuleDylib(
        dylibPath: String,
        priorResult: LCStudioBuildResult
    ) async -> LCStudioBuildResult {
        buildStatus = "Signing & installing module dylib…"
        let sourceURL = URL(fileURLWithPath: dylibPath)
        let prefs = LCBuilderGlobalPreferences.shared
        let rawFolder = prefs.defaultModuleFolder
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "..", with: "")
        let targetFolderURL = rawFolder.isEmpty
            ? LCPath.modulePath
            : LCPath.modulePath.appendingPathComponent(rawFolder, isDirectory: true)
        let displayFolderPrefix = rawFolder.isEmpty ? "Modules/" : "Modules/\(rawFolder)/"

        var updatedDiagnostics = priorResult.diagnostics
        var updatedLog = priorResult.rawLog

        do {
            let installedURL: URL = try await lcRunOffMain {
                let fm = FileManager.default
                try fm.createDirectory(at: targetFolderURL, withIntermediateDirectories: true)
                let destURL = targetFolderURL.appendingPathComponent(sourceURL.lastPathComponent)
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: sourceURL, to: destURL)
                return destURL
            }

            if !rawFolder.isEmpty, !DataManager.shared.model.moduleFolderNames.contains(rawFolder) {
                DataManager.shared.model.moduleFolderNames.append(rawFolder)
                DataManager.shared.model.moduleFolderNames.sort()
            }

            do {
                let patchWarnings = try await LCModuleInstallService.patchAndSignCopiedModules(
                    at: [installedURL],
                    in: targetFolderURL
                )
                for warning in patchWarnings {
                    updatedDiagnostics.append(LCStudioDiagnostic(severity: .warning, message: warning))
                }
                updatedLog += "\nInstalled & signed module dylib at \(displayFolderPrefix)\(installedURL.lastPathComponent)\n"
            } catch {
                let warnMsg = "Copied module to \(displayFolderPrefix)\(installedURL.lastPathComponent), but signing reported: \(error.localizedDescription)"
                updatedDiagnostics.append(LCStudioDiagnostic(severity: .warning, message: warnMsg))
                updatedLog += "\n\(warnMsg)\n"
            }

            let assignBundleID = prefs.defaultModuleAssignBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            if prefs.autoEnableBuiltModules && !assignBundleID.isEmpty {
                let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
                if let targetApp = allApps.first(where: { $0.bundleIdentifier == assignBundleID }) {
                    if !rawFolder.isEmpty {
                        targetApp.uiModuleFolder = rawFolder
                    }
                    if targetApp.uiDontLoadModuleLoader {
                        targetApp.uiDontLoadModuleLoader = false
                    }
                    updatedLog += "Assigned & enabled built module for \(targetApp.displayName) (\(assignBundleID)).\n"
                }
            }

            return LCStudioBuildResult(
                id: priorResult.id,
                projectId: priorResult.projectId,
                succeeded: true,
                durationSeconds: priorResult.durationSeconds,
                backendUsed: priorResult.backendUsed,
                sdkVersion: priorResult.sdkVersion,
                minimumIOSVersion: priorResult.minimumIOSVersion,
                diagnostics: updatedDiagnostics,
                rawLog: updatedLog,
                outputAppPath: priorResult.outputAppPath,
                outputDylibPath: installedURL.path,
                outputIPAPath: priorResult.outputIPAPath,
                installedBundleId: priorResult.installedBundleId,
                timestamp: priorResult.timestamp,
                phaseTimings: priorResult.phaseTimings,
                memoryBeforeBytes: priorResult.memoryBeforeBytes,
                memoryAfterBytes: priorResult.memoryAfterBytes,
                cachedObjectCount: priorResult.cachedObjectCount,
                compiledFileCount: priorResult.compiledFileCount,
                outputFrameworkPath: priorResult.outputFrameworkPath
            )
        } catch {
            let errMsg = "Failed to install module dylib into \(displayFolderPrefix): \(error.localizedDescription)"
            updatedDiagnostics.append(LCStudioDiagnostic(severity: .error, message: errMsg))
            updatedLog += "\n\(errMsg)\n"
            return LCStudioBuildResult(
                id: priorResult.id,
                projectId: priorResult.projectId,
                succeeded: false,
                durationSeconds: priorResult.durationSeconds,
                backendUsed: priorResult.backendUsed,
                sdkVersion: priorResult.sdkVersion,
                minimumIOSVersion: priorResult.minimumIOSVersion,
                diagnostics: updatedDiagnostics,
                rawLog: updatedLog,
                outputAppPath: priorResult.outputAppPath,
                outputDylibPath: priorResult.outputDylibPath,
                outputIPAPath: priorResult.outputIPAPath,
                installedBundleId: priorResult.installedBundleId,
                timestamp: priorResult.timestamp,
                phaseTimings: priorResult.phaseTimings,
                memoryBeforeBytes: priorResult.memoryBeforeBytes,
                memoryAfterBytes: priorResult.memoryAfterBytes,
                cachedObjectCount: priorResult.cachedObjectCount,
                compiledFileCount: priorResult.compiledFileCount,
                outputFrameworkPath: priorResult.outputFrameworkPath
            )
        }
    }

    private func installAndLaunchCompiledApp(
        appPath: String,
        project: LCStudioProjectInfo,
        launchMode: LCStudioLaunchMode,
        attachDebug: Bool,
        showFloatingOverlay: Bool,
        priorResult: LCStudioBuildResult
    ) async -> LCStudioBuildResult {
        buildStatus = "Installing \(project.name)…"
        let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
        var updatedDiagnostics = priorResult.diagnostics
        var updatedLog = priorResult.rawLog

        do {
            let installedApp = try await LCAppInstaller.installCompiledAppBundle(
                at: appURL,
                replacingBundleId: project.bundleIdentifier
            ) { [weak self] _, phase in
                self?.buildStatus = phase
            }

            updatedLog += "\nInstalled \(installedApp.displayName) (\(installedApp.bundleIdentifier)) directly into LiveContainer.\n"

            switch launchMode {
            case .buildOnly, .installOnly, .runInLinux:
                break
            case .installAndStage:
                buildStatus = "Launching \(installedApp.displayName) in Stage…"
                let launchResult = await LCLiveRuntimeLauncher.launch(
                    app: installedApp,
                    mode: .stage,
                    attachDebug: attachDebug,
                    showFloatingAgentOverlay: showFloatingOverlay
                )
                if !launchResult.ok {
                    updatedDiagnostics.append(LCStudioDiagnostic(severity: .warning, message: launchResult.message))
                    updatedLog += "Stage launch warning: \(launchResult.message)\n"
                } else {
                    updatedLog += "Launched \(installedApp.displayName) in Stage (\(launchResult.modeUsed)).\n"
                }
            case .installAndMultitask:
                buildStatus = "Launching \(installedApp.displayName) in Multitask…"
                try await installedApp.runApp(multitask: true)
            case .installAndDebugStudio:
                buildStatus = "Opening \(installedApp.displayName) in Debug Studio…"
                DataManager.shared.model.activeDebugApp = installedApp
            }

            return LCStudioBuildResult(
                id: priorResult.id,
                projectId: priorResult.projectId,
                succeeded: true,
                durationSeconds: priorResult.durationSeconds,
                backendUsed: priorResult.backendUsed,
                sdkVersion: priorResult.sdkVersion,
                minimumIOSVersion: priorResult.minimumIOSVersion,
                diagnostics: updatedDiagnostics,
                rawLog: updatedLog,
                outputAppPath: priorResult.outputAppPath,
                outputDylibPath: priorResult.outputDylibPath,
                outputIPAPath: priorResult.outputIPAPath,
                installedBundleId: installedApp.bundleIdentifier,
                timestamp: priorResult.timestamp,
                phaseTimings: priorResult.phaseTimings,
                memoryBeforeBytes: priorResult.memoryBeforeBytes,
                memoryAfterBytes: priorResult.memoryAfterBytes,
                cachedObjectCount: priorResult.cachedObjectCount,
                compiledFileCount: priorResult.compiledFileCount,
                outputFrameworkPath: priorResult.outputFrameworkPath
            )
        } catch {
            let errMsg = "Install/launch failed: \(error.localizedDescription)"
            updatedDiagnostics.append(LCStudioDiagnostic(severity: .error, message: errMsg))
            updatedLog += "\n\(errMsg)\n"
            return LCStudioBuildResult(
                id: priorResult.id,
                projectId: priorResult.projectId,
                succeeded: false,
                durationSeconds: priorResult.durationSeconds,
                backendUsed: priorResult.backendUsed,
                sdkVersion: priorResult.sdkVersion,
                minimumIOSVersion: priorResult.minimumIOSVersion,
                diagnostics: updatedDiagnostics,
                rawLog: updatedLog,
                outputAppPath: priorResult.outputAppPath,
                outputDylibPath: priorResult.outputDylibPath,
                outputIPAPath: priorResult.outputIPAPath,
                installedBundleId: nil,
                timestamp: priorResult.timestamp,
                phaseTimings: priorResult.phaseTimings,
                memoryBeforeBytes: priorResult.memoryBeforeBytes,
                memoryAfterBytes: priorResult.memoryAfterBytes,
                cachedObjectCount: priorResult.cachedObjectCount,
                compiledFileCount: priorResult.compiledFileCount,
                outputFrameworkPath: priorResult.outputFrameworkPath
            )
        }
    }

    // MARK: - Cache & Memory Inspection + Scoped Cleanup

    func inspectCacheStatus(projectId: String? = nil) async -> LCStudioCacheReport {
        let installedSDKs = LCSDKManager.shared.installedSDKs
        let sdkPairs: [(version: String, sdkPath: String, cachePath: String)] = installedSDKs.map { sdk in
            (sdk.version, sdk.rootPath, LCSDKManager.shared.moduleCacheURL(for: sdk.version).path)
        }
        let toolchainPath = toolchainAvailability.onDevicePath

        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var sdksTotal: Int64 = 0
            var perSDK: [(version: String, sdkBytes: Int64, cacheBytes: Int64)] = []
            for entry in sdkPairs {
                let sdkSize = Self.directorySize(at: URL(fileURLWithPath: entry.sdkPath), fileManager: fm)
                let cacheSize = Self.directorySize(at: URL(fileURLWithPath: entry.cachePath), fileManager: fm)
                sdksTotal += sdkSize
                perSDK.append((version: entry.version, sdkBytes: sdkSize, cacheBytes: cacheSize))
            }

            let moduleCacheTotal = Self.directorySize(at: LCPath.studioModuleCachePath, fileManager: fm)

            var projectBuildsTotal: Int64 = 0
            var selectedProjectBuild: Int64? = nil
            var perProject: [(projectId: String, name: String, bytes: Int64)] = []
            for proj in LCStudioProjectStore.listProjects() {
                let buildDir = LCStudioProjectStore.projectDirectory(id: proj.id).appendingPathComponent(".build", isDirectory: true)
                let bytes = Self.directorySize(at: buildDir, fileManager: fm)
                projectBuildsTotal += bytes
                if proj.id == projectId {
                    selectedProjectBuild = bytes
                }
                if bytes > 0 {
                    perProject.append((projectId: proj.id, name: proj.name, bytes: bytes))
                }
            }
            perProject.sort { $0.bytes > $1.bytes }

            let exportsTotal = Self.directorySize(at: lcExportArtifactDirectoryURL(fileManager: fm), fileManager: fm)

            let toolchainTotal: Int64
            if let toolchainPath {
                let binURL = URL(fileURLWithPath: toolchainPath)
                let parent = binURL.deletingLastPathComponent()
                if parent.pathExtension.lowercased() == "framework" {
                    toolchainTotal = Self.directorySize(at: parent, fileManager: fm)
                } else {
                    let attrs = try? fm.attributesOfItem(atPath: binURL.path)
                    toolchainTotal = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
                }
            } else {
                toolchainTotal = 0
            }

            return LCStudioCacheReport(
                sdksTotalBytes: sdksTotal,
                moduleCacheBytes: moduleCacheTotal,
                projectBuildsBytes: projectBuildsTotal,
                selectedProjectBuildBytes: selectedProjectBuild,
                exportsBytes: exportsTotal,
                toolchainBytes: toolchainTotal,
                availableMemoryBytes: LCBuilderGlobalPreferences.availableMemoryBytes(),
                physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                currentFootprintBytes: LCBuilderGlobalPreferences.currentFootprintBytes(),
                perSDKBytes: perSDK,
                perProjectBuildBytes: perProject
            )
        }.value
    }

    func cleanCaches(
        scope: LCStudioCacheScope,
        projectId: String? = nil,
        sdkVersion: String? = nil
    ) async throws -> Int64 {
        if isBuilding && (scope == .projectBuild || scope == .allProjectBuilds || scope == .moduleCache || scope == .all) {
            throw LCStudioBuildError.buildAlreadyInProgress
        }

        var freed: Int64 = 0

        if scope == .moduleCache || scope == .all {
            freed += try await LCSDKManager.shared.clearModuleCache(for: scope == .all ? nil : sdkVersion)
        }

        let remainingFreed: Int64 = try await lcRunOffMain {
            let fm = FileManager.default
            var localFreed: Int64 = 0

            if scope == .projectBuild, let projectId, !projectId.isEmpty {
                let buildDir = LCStudioProjectStore.projectDirectory(id: projectId).appendingPathComponent(".build", isDirectory: true)
                localFreed += Self.removeDirectoryMeasuringBytes(at: buildDir, fileManager: fm)
            }

            if scope == .allProjectBuilds || scope == .all {
                for proj in LCStudioProjectStore.listProjects() {
                    let buildDir = LCStudioProjectStore.projectDirectory(id: proj.id).appendingPathComponent(".build", isDirectory: true)
                    localFreed += Self.removeDirectoryMeasuringBytes(at: buildDir, fileManager: fm)
                }
            }

            if scope == .exports || scope == .all {
                let exportsDir = lcExportArtifactDirectoryURL(fileManager: fm)
                if let items = try? fm.contentsOfDirectory(at: exportsDir, includingPropertiesForKeys: nil) {
                    for item in items {
                        localFreed += Self.removeDirectoryMeasuringBytes(at: item, fileManager: fm)
                    }
                }
            }

            if scope == .toolchainTemp || scope == .all {
                let tmpDir = fm.temporaryDirectory
                let prefixes = ["LCSDKImport-", "LCSDKDownload-", "LCSDKRange-", "LCRemoteApp-", "LCRemoteFW-", "LCProjectImport-", "LCProjectExport-", "lc_studio_"]
                if let items = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
                    for item in items where prefixes.contains(where: { item.lastPathComponent.hasPrefix($0) }) {
                        localFreed += Self.removeDirectoryMeasuringBytes(at: item, fileManager: fm)
                    }
                }
            }

            return localFreed
        }

        return freed + remainingFreed
    }

    private nonisolated static func directorySize(at url: URL, fileManager fm: FileManager) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: []) else {
            return 0
        }
        var total: Int64 = 0
        for case let item as URL in enumerator {
            guard let vals = try? item.resourceValues(forKeys: keys),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let size = vals.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }

    private nonisolated static func removeDirectoryMeasuringBytes(at url: URL, fileManager fm: FileManager) -> Int64 {
        guard fm.fileExists(atPath: url.path) else { return 0 }
        let bytes = directorySize(at: url, fileManager: fm)
        do {
            try fm.removeItem(at: url)
            return bytes
        } catch {
            return 0
        }
    }
}
