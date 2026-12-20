//
//  LCAgentExtendedDevTools+StudioProjects.swift
//  LiveContainerSwiftUI
//
//  Studio project lifecycle, ZIP/GitHub import-export, and settings inspection
//  handlers for `studio_manage`.
//

import Foundation

extension LCAgentExtendedDevTools {
    // MARK: - 1. studio_manage

    @MainActor
    static func executeStudioManage(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        guard !action.isEmpty else {
            return errorOutcome("Missing required parameter 'action'.")
        }

        switch action {
        case "select_project":
            return studioSelectProject(args: args)
        case "update_project":
            return studioUpdateProject(args: args, activeProjectId: activeProjectId)
        case "clone_project":
            return studioCloneProject(args: args, activeProjectId: activeProjectId)
        case "delete_project":
            return studioDeleteProject(args: args)
        case "get_settings":
            return studioGetSettings(args: args, activeProjectId: activeProjectId)
        case "update_settings":
            return studioUpdateSettings(args: args, activeProjectId: activeProjectId)
        case "reset_builder_prefs":
            return studioResetBuilderPrefs()
        case "toolchain_status":
            return studioToolchainStatus(args: args, activeProjectId: activeProjectId)
        case "toolchain_list_releases":
            return await studioToolchainListReleases(args: args)
        case "toolchain_download":
            return await studioToolchainDownload(args: args, progressHandler: progressHandler)
        case "toolchain_pause":
            return studioToolchainPause()
        case "toolchain_resume":
            return studioToolchainResume()
        case "toolchain_cancel":
            return studioToolchainCancel()
        case "toolchain_import_local":
            return await studioToolchainImportLocal(args: args, progressHandler: progressHandler)
        case "toolchain_resign":
            return await studioToolchainResign(progressHandler: progressHandler)
        case "toolchain_verify":
            return studioToolchainVerify(args: args)
        case "toolchain_delete":
            return studioToolchainDelete(args: args)
        case "remote_builder_script":
            return studioRemoteBuilderScript()
        case "open_builder":
            return studioOpenBuilder(args: args, activeProjectId: activeProjectId)
        case "test_remote_builder":
            return await studioTestRemoteBuilder(args: args, activeProjectId: activeProjectId)
        case "build", "build_with_mode":
            return await studioBuildWithMode(
                args: args,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            )
        case "build_and_install_module":
            return await studioBuildAndInstallModule(
                args: args,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            )
        case "cancel_build":
            return studioCancelBuild()
        case "diagnostics":
            return studioDiagnostics(args: args, activeProjectId: activeProjectId)
        case "export_artifact":
            return await studioExportArtifact(
                args: args,
                activeProjectId: activeProjectId,
                progressHandler: progressHandler
            )
        case "cache_manage":
            return await studioCacheManage(args: args, activeProjectId: activeProjectId)
        case "export_zip":
            return await studioExportZip(args: args, activeProjectId: activeProjectId)
        case "import_zip":
            return await studioImportZip(args: args)
        case "import_github":
            return await studioImportGitHub(args: args)
        // Legacy sdk_* compatibility fallbacks delegated to sdk_manage (LCAgentSDKTools).
        case "sdk_list":
            var forwarded = args
            forwarded["action"] = .string("list")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        case "sdk_set_default":
            var forwarded = args
            forwarded["action"] = .string("set_default")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        case "sdk_import":
            var forwarded = args
            forwarded["action"] = .string("import_local")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        case "sdk_delete":
            var forwarded = args
            forwarded["action"] = .string("delete")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        case "sdk_clear_cache":
            var forwarded = args
            forwarded["action"] = .string("clear_cache")
            return await LCAgentSDKTools.execute(args: forwarded, progressHandler: progressHandler)
        default:
            return errorOutcome("Unknown studio_manage action '\(action)'.")
        }
    }

    static func resolveProjectId(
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
    private static func studioSelectProject(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: nil, allowActiveDefault: false) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            return errorOutcome("Studio project '\(projectId)' was not found.")
        }

        LCAgentSessionManager.shared.selectProject(id: project.id)
        DataManager.shared.model.builderRequestedProjectId = project.id
        let settings = LCStudioBuildManager.shared.loadSettings(for: project.id)
        return scrubbedCappedOutcome(
            """
            Selected Studio project '\(project.name)':
            - project_id: \(project.id)
            - bundle_identifier: \(project.bundleIdentifier)
            - target_type: \(settings.targetType.rawValue)
            - sdk_version: \(settings.sdkVersion) (min iOS \(settings.minimumIOSVersion))
            """
        )
    }

    @MainActor
    private static func studioUpdateProject(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        let newNameArg = trimmedArg(args, "name")
        let newBundleArg = trimmedArg(args, "bundle_identifier")
        guard !newNameArg.isEmpty || !newBundleArg.isEmpty else {
            return errorOutcome("Provide at least one of 'name' or 'bundle_identifier' for update_project.")
        }

        do {
            let updated = try LCStudioProjectStore.updateProjectMetadata(
                id: projectId,
                name: newNameArg.isEmpty ? nil : newNameArg,
                bundleIdentifier: newBundleArg.isEmpty ? nil : newBundleArg
            )
            LCAgentSessionManager.shared.reloadAll()
            return scrubbedCappedOutcome(
                """
                Updated Studio project metadata:
                - project_id: \(updated.id)
                - name: \(updated.name)
                - bundle_identifier: \(updated.bundleIdentifier)
                - sdk_version: \(updated.sdkVersion) (min iOS \(updated.minimumIOSVersion))
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
    }

    @MainActor
    private static func studioCloneProject(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let projectId: String
        switch resolveProjectId(args: args, activeProjectId: activeProjectId, allowActiveDefault: true) {
        case .resolved(let id): projectId = id
        case .failure(let err): return err
        }

        let newName = trimmedArg(args, "new_name").isEmpty ? trimmedArg(args, "name") : trimmedArg(args, "new_name")
        guard !newName.isEmpty else {
            return errorOutcome("Missing required parameter 'new_name' for clone_project.")
        }
        let newBundle = trimmedArg(args, "new_bundle_identifier")

        do {
            let cloned = try LCStudioProjectStore.cloneProject(
                id: projectId,
                newName: newName,
                newBundleIdentifier: newBundle.isEmpty ? nil : newBundle
            )
            LCAgentSessionManager.shared.reloadAll()
            let fileCount = LCStudioProjectStore.listRelativeFiles(projectId: cloned.id).count
            return scrubbedCappedOutcome(
                """
                Cloned Studio project '\(projectId)' -> '\(cloned.name)':
                - new_project_id: \(cloned.id)
                - bundle_identifier: \(cloned.bundleIdentifier)
                - sdk_version: \(cloned.sdkVersion) (min iOS \(cloned.minimumIOSVersion))
                - files: \(fileCount)
                """
            )
        } catch {
            return errorOutcome(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))
        }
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

        let prefs = LCBuilderGlobalPreferences.shared
        let availMem = LCBuilderGlobalPreferences.availableMemoryBytes()
        let footprint = LCBuilderGlobalPreferences.currentFootprintBytes()
        let physMem = ProcessInfo.processInfo.physicalMemory

        let hasToken = LCAgentKeychain.hasRemoteBuilderToken(for: projectId)
        let isSDKInstalled = sdkManager.installedSDKs.contains { $0.version == settings.sdkVersion }
        let validTargets = sdkManager.validDeploymentTargets(for: settings.sdkVersion)
        let trimmedURL = settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let scrubbedURL = trimmedURL.isEmpty
            ? "(not configured)"
            : LCAgentKeychain.scrubSecrets(from: trimmedURL)
        let customToolchain = prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let scrubbedCustomToolchain = customToolchain.isEmpty
            ? "(not configured)"
            : LCAgentKeychain.scrubSecrets(from: customToolchain)

        var lines: [String] = [
            "Builder → Settings → Toolchain: \(project.name) (\(project.id))",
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
            "- linked_frameworks: \(settings.linkedFrameworks.isEmpty ? "[]" : settings.linkedFrameworks.joined(separator: ", "))",
            "- swift_flags: \(settings.swiftFlags.isEmpty ? "[]" : settings.swiftFlags.joined(separator: " "))",
            "- c_flags: \(settings.cFlags.isEmpty ? "[]" : settings.cFlags.joined(separator: " "))",
            "- bridging_header: \((settings.bridgingHeaderPath?.isEmpty == false) ? settings.bridgingHeaderPath! : "(none)")",
            "- max_compile_jobs: \(settings.maxCompileJobs == 0 ? "0 (inherit global)" : "\(settings.maxCompileJobs)")",
            "- low_memory_mode: \(settings.lowMemoryMode)",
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

        if settings.infoPlistEntries.isEmpty {
            lines.append("- info_plist_entries: {}")
        } else {
            lines.append("- info_plist_entries (\(settings.infoPlistEntries.count)):")
            for key in settings.infoPlistEntries.keys.sorted() {
                let valStr = settings.infoPlistEntries[key].map(formatJSONValueCompact) ?? ""
                lines.append("  - \(key): \(valStr)")
            }
        }

        if settings.entitlements.isEmpty {
            lines.append("- entitlements: {}")
        } else {
            lines.append("- entitlements (\(settings.entitlements.count)):")
            for key in settings.entitlements.keys.sorted() {
                let valStr = settings.entitlements[key].map(formatJSONValueCompact) ?? ""
                lines.append("  - \(key): \(valStr)")
            }
        }

        lines.append("")
        lines.append("Global Builder Preferences & Memory Telemetry:")
        lines.append("- memory_cap_mb: \(prefs.memoryCapMB == 0 ? "0 (Auto)" : "\(prefs.memoryCapMB) MB")")
        lines.append("- max_parallel_jobs: \(prefs.maxParallelJobs == 0 ? "0 (Auto)" : "\(prefs.maxParallelJobs)") (effective_jobs=\(prefs.effectiveCompileJobs))")
        lines.append("- global_low_memory_mode: \(prefs.lowMemoryMode)")
        lines.append("- auto_install_built_modules: \(prefs.autoInstallBuiltModules)")
        lines.append("- default_module_folder: \(prefs.defaultModuleFolder.isEmpty ? "(global Modules/)" : prefs.defaultModuleFolder)")
        lines.append("- auto_enable_built_modules: \(prefs.autoEnableBuiltModules)")
        lines.append("- default_module_assign_bundle_id: \(prefs.defaultModuleAssignBundleID.isEmpty ? "(none)" : prefs.defaultModuleAssignBundleID)")
        lines.append("- custom_toolchain_url: \(scrubbedCustomToolchain)")
        lines.append("- live_lint_enabled: \(prefs.liveLintEnabled)")
        lines.append("- live_typecheck_enabled: \(prefs.liveTypecheckEnabled)")
        lines.append("- live_linux_lint_enabled: \(prefs.liveLinuxLintEnabled)")
        lines.append("- os_proc_available_memory: \(formatMemoryMB(availMem)) (\(availMem) bytes)")
        lines.append("- phys_footprint: \(formatMemoryMB(footprint)) (\(footprint) bytes)")
        lines.append("- physical_memory: \(formatMemoryMB(physMem))")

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

    static func formatMemoryMB(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / Double(1024 * 1024)
        return String(format: "%.1f MB", mb)
    }

    private static func formatJSONValueCompact(_ value: LCJSONValue) -> String {
        if let data = try? JSONEncoder().encode(value),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "\(value)"
    }
}
