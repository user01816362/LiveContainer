//
//  LCAgentExtendedDevTools+StudioBuildAndSDK.swift
//  LiveContainerSwiftUI
//
//  Studio build execution, module installation, diagnostics, artifact export,
//  and cache management handlers for `studio_manage`.
//

import Foundation

extension LCAgentExtendedDevTools {
    @MainActor
    static func studioBuildWithMode(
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
    static func studioBuildAndInstallModule(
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
    static func studioCancelBuild() -> LCAgentToolExecutionOutcome {
        let buildManager = LCStudioBuildManager.shared
        guard buildManager.isBuilding else {
            return LCAgentToolExecutionOutcome(content: "No Studio build is currently running.")
        }
        buildManager.cancelBuild()
        return LCAgentToolExecutionOutcome(content: "Requested cancellation of the active Studio build.")
    }

    @MainActor
    static func studioDiagnostics(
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
    static func studioExportArtifact(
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
    static func studioCacheManage(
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
}
