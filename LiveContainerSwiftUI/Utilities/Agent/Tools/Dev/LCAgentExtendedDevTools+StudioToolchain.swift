//
//  LCAgentExtendedDevTools+StudioToolchain.swift
//  LiveContainerSwiftUI
//
//  Studio toolchain, SDK release, and remote builder handlers for `studio_manage`.
//

import Foundation

extension LCAgentExtendedDevTools {
    @MainActor
    static func studioToolchainStatus(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let buildManager = LCStudioBuildManager.shared
        let sdkManager = LCSDKManager.shared
        let prefs = LCBuilderGlobalPreferences.shared
        let toolchainManager = LCToolchainManager.shared
        buildManager.refreshToolchainAvailability()
        sdkManager.reloadSDKs()

        let customPath = resolveCustomToolchainPath(args: args, prefs: prefs)
        let inspection = toolchainManager.refreshInspection(customPath: customPath)
        let avail = LCStudioToolchainAvailability.detect()
        let availMem = LCBuilderGlobalPreferences.availableMemoryBytes()
        let footprint = LCBuilderGlobalPreferences.currentFootprintBytes()
        let physMem = ProcessInfo.processInfo.physicalMemory

        var lines: [String] = [
            "Builder Toolchain & Memory Status:",
            "- on_device_ready: \(inspection.isReadyForOnDeviceBuild)",
            "- on_device_available: \(avail.onDeviceFrameworkPresent)",
            "- location: \(inspection.location.rawValue)",
            "- signature_state: \(inspection.signatureState.rawValue)",
            "- has_p12_signing_cert: \(toolchainManager.hasP12SigningCertificate())",
            "- summary: \(inspection.summary)",
            "- availability_description: \(avail.description)"
        ]
        if let fwPath = inspection.frameworkPath {
            lines.append("- framework_path: \(fwPath)")
        }
        if let binPath = inspection.binaryPath ?? avail.onDevicePath {
            lines.append("- binary_path: \(binPath)")
        }
        if let swiftTag = inspection.swiftTag {
            lines.append("- swift_tag: \(swiftTag)")
        }
        if let sdkBuilt = inspection.builtWithSDKVersion {
            lines.append("- built_with_sdk_version: \(sdkBuilt)")
        }
        lines.append("- components: swift_frontend=\(inspection.hasSwiftFrontend), clang=\(inspection.hasClang), linker=\(inspection.hasLinker), resource_dir=\(inspection.hasResourceDir), compiler_rt=\(inspection.hasCompilerRT)")
        lines.append("- macros: plugins=\(inspection.macroPluginCount), in_process_plugin_server=\(inspection.hasInProcessPluginServer), os_compat=\(inspection.hasMacroOSCompat)")
        lines.append("- disk_size: \(formatBytes(inspection.diskBytes)) (\(inspection.diskBytes) bytes)")
        if !inspection.issues.isEmpty {
            lines.append("- issues (\(inspection.issues.count)):")
            for issue in inspection.issues {
                lines.append("  • \(issue)")
            }
        }
        lines.append("- is_building: \(buildManager.isBuilding)\(buildManager.buildStatus.isEmpty ? "" : " (\(buildManager.buildStatus))")")
        lines.append("- is_downloading_toolchain: \(toolchainManager.isDownloading) (paused=\(toolchainManager.isDownloadPaused), progress=\(Int((toolchainManager.downloadProgress * 100).rounded()))%)")
        lines.append("- os_proc_available_memory: \(formatMemoryMB(availMem)) (\(availMem) bytes)")
        lines.append("- phys_footprint: \(formatMemoryMB(footprint)) (\(footprint) bytes)")
        lines.append("- physical_memory: \(formatMemoryMB(physMem))")
        lines.append("- memory_cap_mb: \(prefs.memoryCapMB == 0 ? "0 (Auto)" : "\(prefs.memoryCapMB) MB")")
        lines.append("- max_parallel_jobs: \(prefs.maxParallelJobs == 0 ? "0 (Auto)" : "\(prefs.maxParallelJobs)") (effective_jobs=\(prefs.effectiveCompileJobs))")
        lines.append("- global_low_memory_mode: \(prefs.lowMemoryMode)")
        if !prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("- custom_toolchain_url: \(LCAgentKeychain.scrubSecrets(from: prefs.customToolchainURL))")
        }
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
            lines.append("  - target_type: \(settings.targetType.rawValue)")
            lines.append("  - preferred_backend: \(settings.preferredBackend.rawValue)")
            lines.append("  - configured_sdk: \(settings.sdkVersion) (resolved_local=\(resolvedSDK?.version ?? "none"))")
            lines.append("  - remote_builder_url: \(remoteURL)")
            lines.append("  - remote_builder_auth_mode: \(settings.remoteBuilderAuthMode.rawValue)")
            lines.append("  - has_remote_builder_token: \(LCAgentKeychain.hasRemoteBuilderToken(for: projectId))")
        }

        return scrubbedCappedOutcome(lines.joined(separator: "\n"))
    }

    @MainActor
    static func studioToolchainListReleases(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let repoArg = trimmedArg(args, "repo")
        let repo = repoArg.isEmpty ? LCToolchainManager.defaultReleaseRepo : repoArg

        do {
            let assets = try await LCToolchainManager.shared.fetchAvailableReleases(repo: repo)
            if assets.isEmpty {
                return LCAgentToolExecutionOutcome(
                    content: "No downloadable LCToolchain release archives found in '\(repo)'."
                )
            }
            var lines: [String] = [
                "Available LCToolchain Releases (\(repo) — \(assets.count) archive(s)):"
            ]
            for (idx, asset) in assets.enumerated() {
                let pub = asset.publishedAt.map { " | published=\($0)" } ?? ""
                lines.append("\(idx + 1). \(asset.tagName) — \(asset.releaseName)\(pub)")
                lines.append("   - asset: \(asset.assetName) (\(formatBytes(asset.sizeBytes)), \(asset.sizeBytes) bytes)")
                lines.append("   - download_url: \(asset.downloadURL)")
                if let shaURL = asset.sha256URL, !shaURL.isEmpty {
                    lines.append("   - sha256_url: \(shaURL)")
                }
            }
            return scrubbedCappedOutcome(lines.joined(separator: "\n"))
        } catch {
            return errorOutcome("Failed to list toolchain releases for '\(repo)': \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    static func studioToolchainDownload(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let rawURL = trimmedArg(args, "url")
        let releaseTag = trimmedArg(args, "release_tag")
        let repoArg = trimmedArg(args, "repo")
        let repo = repoArg.isEmpty ? LCToolchainManager.defaultReleaseRepo : repoArg
        var expectedSHA256: String? = {
            let s = trimmedArg(args, "sha256").lowercased()
            return s.isEmpty ? nil : s
        }()

        if let sha = expectedSHA256 {
            let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
            guard sha.count == 64 && sha.unicodeScalars.allSatisfy({ hexChars.contains($0) }) else {
                return errorOutcome("Invalid 'sha256' value. Expected a 64-character hexadecimal SHA-256 digest.")
            }
        }

        let resolvedURLString: String
        var resolvedLabel = "LCToolchain"

        if !rawURL.isEmpty {
            do {
                let validated = try LCAgentEndpointValidator.validate(rawURL)
                resolvedURLString = validated.absoluteString
                resolvedLabel = validated.lastPathComponent
            } catch {
                return errorOutcome("Invalid toolchain download URL: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
            }
        } else {
            progressHandler?("Fetching toolchain releases…", repo)
            do {
                let releases = try await LCToolchainManager.shared.fetchAvailableReleases(repo: repo)
                guard !releases.isEmpty else {
                    return errorOutcome("No downloadable LCToolchain releases found in '\(repo)'. Pass an explicit 'url' or import a local archive via toolchain_import_local.")
                }
                let chosen: LCToolchainReleaseAsset
                if !releaseTag.isEmpty {
                    guard let match = releases.first(where: { $0.tagName.caseInsensitiveCompare(releaseTag) == .orderedSame }) else {
                        let availableTags = releases.map(\.tagName).joined(separator: ", ")
                        return errorOutcome("Toolchain release tag '\(releaseTag)' was not found in '\(repo)'. Available tags: \(availableTags).")
                    }
                    chosen = match
                } else {
                    chosen = releases[0]
                }
                resolvedURLString = chosen.downloadURL
                resolvedLabel = "\(chosen.tagName) (\(chosen.assetName))"

                if expectedSHA256 == nil, let shaURLString = chosen.sha256URL, !shaURLString.isEmpty {
                    expectedSHA256 = await fetchOptionalSHA256Checksum(from: shaURLString)
                }
            } catch {
                return errorOutcome("Failed to resolve toolchain release from '\(repo)': \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
            }
        }

        progressHandler?("Downloading LCToolchain…", resolvedLabel)
        do {
            let inspection = try await LCToolchainManager.shared.downloadAndInstallToolchain(
                from: resolvedURLString,
                expectedSHA256: expectedSHA256
            )
            LCStudioBuildManager.shared.refreshToolchainAvailability()
            progressHandler?("Toolchain installed", inspection.summary)
            return scrubbedCappedOutcome(
                formatToolchainInspection(
                    title: "Downloaded, installed, and signed on-device LCToolchain (\(resolvedLabel)):",
                    inspection: inspection
                ),
                isError: !inspection.isReadyForOnDeviceBuild
            )
        } catch {
            return errorOutcome("Failed to download/install LCToolchain: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    static func studioToolchainImportLocal(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let rawPath = trimmedArg(args, "path")
        guard !rawPath.isEmpty else {
            return errorOutcome("Missing required parameter 'path' for toolchain_import_local (.zip or .tar.xz archive inside Documents/, StudioProjects/, AppGroup/, Modules/, or tmp/).")
        }

        let archiveURL: URL
        switch resolveAllowedLocalPath(rawPath) {
        case .resolved(let url): archiveURL = url
        case .failure(let err): return err
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: archiveURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return errorOutcome("Toolchain archive file not found at '\(rawPath)'.")
        }

        progressHandler?("Importing LCToolchain…", archiveURL.lastPathComponent)
        do {
            let inspection = try await LCToolchainManager.shared.importLocalToolchainArchive(from: archiveURL)
            LCStudioBuildManager.shared.refreshToolchainAvailability()
            progressHandler?("Toolchain imported", inspection.summary)
            return scrubbedCappedOutcome(
                formatToolchainInspection(
                    title: "Imported on-device LCToolchain from '\(archiveURL.lastPathComponent)':",
                    inspection: inspection
                ),
                isError: !inspection.isReadyForOnDeviceBuild
            )
        } catch {
            return errorOutcome("Failed to import local toolchain archive: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    static func studioToolchainResign(
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        progressHandler?("Re-signing LCToolchain…", "Applying stored P12 certificate…")
        do {
            let inspection = try await LCToolchainManager.shared.resignManagedToolchain()
            LCStudioBuildManager.shared.refreshToolchainAvailability()
            progressHandler?("Toolchain re-signed", inspection.summary)
            return scrubbedCappedOutcome(
                formatToolchainInspection(
                    title: "Re-signed managed on-device LCToolchain:",
                    inspection: inspection
                ),
                isError: !inspection.isReadyForOnDeviceBuild
            )
        } catch {
            return errorOutcome("Failed to re-sign managed toolchain: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    static func studioToolchainVerify(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        let customPath = resolveCustomToolchainPath(args: args, prefs: LCBuilderGlobalPreferences.shared)
        let inspection = LCToolchainManager.shared.verifyToolchain(customPath: customPath)
        return scrubbedCappedOutcome(
            formatToolchainInspection(
                title: "LCToolchain Verification Report:",
                inspection: inspection
            ),
            isError: !inspection.isReadyForOnDeviceBuild
        )
    }

    @MainActor
    static func studioResetBuilderPrefs() -> LCAgentToolExecutionOutcome {
        let prefs = LCBuilderGlobalPreferences.shared
        prefs.resetToDefaults()
        return LCAgentToolExecutionOutcome(
            content: """
            Reset global Builder preferences (LCBuilderGlobalPreferences) to defaults:
            - memory_cap_mb: \(prefs.memoryCapMB) (Auto)
            - max_parallel_jobs: \(prefs.maxParallelJobs) (Auto, effective_jobs=\(prefs.effectiveCompileJobs))
            - global_low_memory_mode: \(prefs.lowMemoryMode)
            - auto_install_built_modules: \(prefs.autoInstallBuiltModules)
            - default_module_folder: (global Modules/)
            - auto_enable_built_modules: \(prefs.autoEnableBuiltModules)
            - default_module_assign_bundle_id: (none)
            - custom_toolchain_url: (not configured)
            - live_lint_enabled: \(prefs.liveLintEnabled)
            - live_typecheck_enabled: \(prefs.liveTypecheckEnabled)
            - live_linux_lint_enabled: \(prefs.liveLinuxLintEnabled)
            """
        )
    }

    @MainActor
    static func studioToolchainPause() -> LCAgentToolExecutionOutcome {
        let manager = LCToolchainManager.shared
        guard manager.isDownloading else {
            return LCAgentToolExecutionOutcome(content: "No LCToolchain download is currently in progress.")
        }
        if manager.isDownloadPaused {
            return LCAgentToolExecutionOutcome(content: "LCToolchain download is already paused (\(Int((manager.downloadProgress * 100).rounded()))%).")
        }
        manager.pauseDownload()
        return LCAgentToolExecutionOutcome(
            content: "Paused LCToolchain download at \(Int((manager.downloadProgress * 100).rounded()))% (\(manager.statusMessage))."
        )
    }

    @MainActor
    static func studioToolchainResume() -> LCAgentToolExecutionOutcome {
        let manager = LCToolchainManager.shared
        guard manager.isDownloading else {
            return LCAgentToolExecutionOutcome(content: "No LCToolchain download is currently in progress.")
        }
        if !manager.isDownloadPaused {
            return LCAgentToolExecutionOutcome(content: "LCToolchain download is already running (\(Int((manager.downloadProgress * 100).rounded()))%).")
        }
        manager.resumeDownload()
        return LCAgentToolExecutionOutcome(
            content: "Resumed LCToolchain download from \(Int((manager.downloadProgress * 100).rounded()))% (\(manager.statusMessage))."
        )
    }

    @MainActor
    static func studioToolchainCancel() -> LCAgentToolExecutionOutcome {
        let manager = LCToolchainManager.shared
        let wasDownloading = manager.isDownloading
        manager.cancelDownload()
        return LCAgentToolExecutionOutcome(
            content: wasDownloading
                ? "Cancelled active LCToolchain download."
                : "Called toolchain cancel (no active LCToolchain download was running)."
        )
    }

    @MainActor
    static func studioToolchainDelete(args: [String: LCJSONValue]) -> LCAgentToolExecutionOutcome {
        guard isConfirmed(args) else {
            return confirmRequiredOutcome("toolchain_delete")
        }
        if LCStudioBuildManager.shared.isBuilding {
            return errorOutcome("Cannot delete the managed toolchain while a build is in progress. Call cancel_build first.")
        }
        do {
            try LCToolchainManager.shared.deleteManagedToolchain()
            LCStudioBuildManager.shared.refreshToolchainAvailability()
            let updated = LCToolchainManager.shared.refreshInspection()
            return scrubbedCappedOutcome(
                formatToolchainInspection(
                    title: "Deleted managed downloaded LCToolchain. Updated status:",
                    inspection: updated
                )
            )
        } catch {
            return errorOutcome("Failed to delete managed toolchain: \(LCAgentKeychain.scrubSecrets(from: error.localizedDescription))")
        }
    }

    @MainActor
    static func studioRemoteBuilderScript() -> LCAgentToolExecutionOutcome {
        let script = LCStudioBuildManager.shared.macCompanionServerScript
        let header = """
        Mac Companion LAN Xcode Builder Script (optional remote Mac building):
        Save as `lc_studio_builder.py` on a Mac with Xcode installed and run:
            python3 lc_studio_builder.py --port 8787 --token <secret>
        Then configure the URL in Builder → Settings → Toolchain.

        ```python
        \(script)
        ```
        """
        return scrubbedCappedOutcome(header, maxBytes: max(maxOutputBytes, header.utf8.count + 256))
    }

    @MainActor
    static func studioOpenBuilder(
        args: [String: LCJSONValue],
        activeProjectId: String?
    ) -> LCAgentToolExecutionOutcome {
        let rawTab = trimmedArg(args, "tab").lowercased()
        let tab: LCBuilderTab
        if rawTab.isEmpty {
            tab = .projects
        } else if let parsed = LCBuilderTab(rawValue: rawTab) {
            tab = parsed
        } else {
            return errorOutcome("Invalid tab '\(rawTab)'. Allowed: projects, editor, console, sdks, settings.")
        }

        let explicitProjectId = trimmedArg(args, "project_id")
        let projectId: String?
        if !explicitProjectId.isEmpty {
            guard isSafeSingleComponent(explicitProjectId) else {
                return errorOutcome("Invalid Studio project_id '\(explicitProjectId)'.")
            }
            projectId = explicitProjectId
        } else if let active = activeProjectId?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !active.isEmpty, isSafeSingleComponent(active) {
            projectId = active
        } else {
            projectId = nil
        }

        let rawFilePath = trimmedArg(args, "file_path")
        let filePath: String? = rawFilePath.isEmpty ? nil : rawFilePath
        let line: Int? = {
            guard let l = args["line"]?.intValue, l > 0 else { return nil }
            return l
        }()

        DataManager.shared.model.openBuilder(
            tab: tab,
            projectId: projectId,
            filePath: filePath,
            line: line
        )

        var details: [String] = ["tab=\(tab.rawValue)"]
        if let projectId { details.append("project_id=\(projectId)") }
        if let filePath { details.append("file_path=\(filePath)") }
        if let line { details.append("line=\(line)") }
        return LCAgentToolExecutionOutcome(
            content: "Opened LiveContainer Builder (\(details.joined(separator: ", ")))."
        )
    }

    @MainActor
    private static func resolveCustomToolchainPath(
        args: [String: LCJSONValue],
        prefs: LCBuilderGlobalPreferences
    ) -> String? {
        let explicit = trimmedArg(args, "custom_path")
        if !explicit.isEmpty { return explicit }
        let fallbackPath = trimmedArg(args, "path")
        if !fallbackPath.isEmpty { return fallbackPath }
        let prefURL = prefs.customToolchainURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return prefURL.hasPrefix("/") ? prefURL : nil
    }

    @MainActor
    private static func formatToolchainInspection(
        title: String,
        inspection: LCToolchainInspection
    ) -> String {
        var lines: [String] = [
            title,
            "- is_ready_for_on_device_build: \(inspection.isReadyForOnDeviceBuild)",
            "- location: \(inspection.location.rawValue)",
            "- signature_state: \(inspection.signatureState.rawValue)",
            "- has_p12_signing_cert: \(LCToolchainManager.shared.hasP12SigningCertificate())",
            "- summary: \(inspection.summary)"
        ]
        if let fwPath = inspection.frameworkPath {
            lines.append("- framework_path: \(fwPath)")
        }
        if let binPath = inspection.binaryPath {
            lines.append("- binary_path: \(binPath)")
        }
        if let swiftTag = inspection.swiftTag {
            lines.append("- swift_tag: \(swiftTag)")
        }
        if let sdkBuilt = inspection.builtWithSDKVersion {
            lines.append("- built_with_sdk_version: \(sdkBuilt)")
        }
        lines.append("- components: swift_frontend=\(inspection.hasSwiftFrontend), clang=\(inspection.hasClang), linker=\(inspection.hasLinker), resource_dir=\(inspection.hasResourceDir), compiler_rt=\(inspection.hasCompilerRT)")
        lines.append("- macros: plugins=\(inspection.macroPluginCount), in_process_plugin_server=\(inspection.hasInProcessPluginServer), os_compat=\(inspection.hasMacroOSCompat)")
        lines.append("- disk_size: \(formatBytes(inspection.diskBytes)) (\(inspection.diskBytes) bytes)")
        if !inspection.issues.isEmpty {
            lines.append("- issues (\(inspection.issues.count)):")
            for issue in inspection.issues {
                lines.append("  • \(issue)")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func fetchOptionalSHA256Checksum(from urlString: String) async -> String? {
        guard let url = try? LCAgentEndpointValidator.validate(urlString) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("LiveContainer-Agent", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        for token in text.components(separatedBy: .whitespacesAndNewlines) {
            let lower = token.lowercased()
            if lower.count == 64 && lower.unicodeScalars.allSatisfy({ hexChars.contains($0) }) {
                return lower
            }
        }
        return nil
    }

    @MainActor
    static func studioTestRemoteBuilder(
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
}
