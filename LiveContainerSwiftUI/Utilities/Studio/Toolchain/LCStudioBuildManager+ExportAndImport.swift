//
//  LCStudioBuildManager+ExportAndImport.swift
//  LiveContainerSwiftUI
//
//  Standalone IPA export, unified multi-artifact export (.ipa/.dylib/.framework/.deb),
//  project ZIP export/import, and GitHub repository zipball import.
//

import Foundation

extension LCStudioBuildManager {
    // MARK: - Standalone IPA Export

    func exportIPA(projectId: String) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }

        let settings = loadSettings(for: projectId)
        guard settings.targetType == .app else {
            throw LCStudioBuildError.packagingFailed(
                "Standalone IPA export is only available for iOS App targets (current target: \(settings.targetType.displayName)). Switch Target Type to iOS App in Builder → Settings."
            )
        }

        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)

        var appBundleURL = locateBuiltAppBundle(projectId: projectId, projectDir: projectDir)
        if let existingAppURL = appBundleURL {
            let isFresh: Bool = (try? await lcRunOffMain {
                Self.isBuiltAppBundleUpToDate(existingAppURL, in: projectDir)
            }) ?? false
            if !isFresh {
                appBundleURL = nil
            }
        }

        if appBundleURL == nil {
            let buildResult = await build(projectId: projectId, launchMode: .buildOnly)
            guard buildResult.succeeded else {
                let firstErr = buildResult.diagnostics.first(where: { $0.severity == .error })?.message
                throw LCStudioBuildError.noBuildArtifact(firstErr ?? buildResult.summaryText)
            }
            if let builtPath = buildResult.outputAppPath {
                appBundleURL = URL(fileURLWithPath: builtPath, isDirectory: true)
            } else {
                appBundleURL = locateBuiltAppBundle(projectId: projectId, projectDir: projectDir)
            }
        }

        guard let resolvedAppURL = appBundleURL else {
            throw LCStudioBuildError.noBuildArtifact("Build produced no .app bundle (target type: \(settings.targetType.displayName)).")
        }

        // Reload settings in case the fresh build incremented `buildNumber`.
        let finalSettings = loadSettings(for: projectId)
        let ipaURL: URL = try await lcRunOffMain {
            try LCStudioIPAExporter.exportStandaloneIPA(
                appBundleURL: resolvedAppURL,
                project: project,
                settings: finalSettings
            )
        }

        if let prior = lastBuildByProject[projectId] {
            lastBuildByProject[projectId] = LCStudioBuildResult(
                id: prior.id,
                projectId: prior.projectId,
                succeeded: prior.succeeded,
                durationSeconds: prior.durationSeconds,
                backendUsed: prior.backendUsed,
                sdkVersion: prior.sdkVersion,
                minimumIOSVersion: prior.minimumIOSVersion,
                diagnostics: prior.diagnostics,
                rawLog: prior.rawLog,
                outputAppPath: prior.outputAppPath,
                outputDylibPath: prior.outputDylibPath,
                outputIPAPath: ipaURL.path,
                installedBundleId: prior.installedBundleId,
                timestamp: prior.timestamp,
                phaseTimings: prior.phaseTimings,
                memoryBeforeBytes: prior.memoryBeforeBytes,
                memoryAfterBytes: prior.memoryAfterBytes,
                cachedObjectCount: prior.cachedObjectCount,
                compiledFileCount: prior.compiledFileCount,
                outputFrameworkPath: prior.outputFrameworkPath
            )
        }

        return ipaURL
    }

    private func locateBuiltAppBundle(projectId: String, projectDir: URL) -> URL? {
        let fm = FileManager.default
        if let lastPath = lastBuildByProject[projectId]?.outputAppPath {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: lastPath, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: lastPath, isDirectory: true)
            }
        }
        let buildDir = projectDir.appendingPathComponent(".build", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: buildDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return items.first { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return vals?.isDirectory == true
                && vals?.isSymbolicLink != true
                && url.lastPathComponent.hasSuffix(".app")
        }
    }

    private nonisolated static func isBuiltAppBundleUpToDate(_ appBundleURL: URL, in projectDir: URL) -> Bool {
        let fm = FileManager.default
        let targetURL = LCBoundedFileReader.resolveMachOExecutableURL(for: appBundleURL) ?? appBundleURL
        guard let appDate = (try? targetURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? (try? appBundleURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) else {
            return false
        }

        guard let enumerator = fm.enumerator(
            at: projectDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) else {
            return false
        }

        for case let itemURL as URL in enumerator {
            let name = itemURL.lastPathComponent
            let vals = try? itemURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
            if vals?.isSymbolicLink == true {
                if vals?.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if vals?.isDirectory == true {
                if name == ".build" || name == "agent" || name == ".git" || name == "__MACOSX" {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard vals?.isRegularFile == true, name != ".DS_Store" else { continue }
            if let modDate = vals?.contentModificationDate, modDate > appDate {
                return false
            }
        }

        return true
    }

    // MARK: - Unified Artifact Export (.ipa / .dylib / .framework / .deb / Project ZIP)

    func exportArtifact(
        projectId: String,
        artifact: LCStudioExportArtifact
    ) async throws -> URL {
        switch artifact {
        case .ipa:
            return try await exportIPA(projectId: projectId)
        case .projectZip:
            return try await exportProjectZip(projectId: projectId)
        case .framework:
            return try await exportFrameworkArtifact(projectId: projectId)
        case .dylib:
            return try await exportDylibArtifact(projectId: projectId)
        case .deb:
            return try await exportDebArtifact(projectId: projectId, rootless: true)
        case .debRootful:
            return try await exportDebArtifact(projectId: projectId, rootless: false)
        }
    }

    func exportArtifact(
        projectId: String,
        artifact: String
    ) async throws -> URL {
        let normalized = artifact.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let kind: LCStudioExportArtifact
        switch normalized {
        case "ipa": kind = .ipa
        case "dylib", "module", "module_dylib": kind = .dylib
        case "framework", "framework_zip": kind = .framework
        case "deb", "deb_rootless", "rootless_deb": kind = .deb
        case "deb_rootful", "rootful_deb": kind = .debRootful
        case "project_zip", "project", "zip": kind = .projectZip
        default:
            throw LCStudioBuildError.packagingFailed("Unsupported export artifact kind '\(artifact)'.")
        }
        return try await exportArtifact(projectId: projectId, artifact: kind)
    }

    private func exportFrameworkArtifact(projectId: String) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }
        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
        var frameworkURL = locateBuiltFrameworkBundle(projectId: projectId, projectDir: projectDir)
        if frameworkURL == nil {
            let buildResult = await build(projectId: projectId, launchMode: .buildOnly)
            guard buildResult.succeeded else {
                let firstErr = buildResult.diagnostics.first(where: { $0.severity == .error })?.message
                throw LCStudioBuildError.noBuildArtifact(firstErr ?? buildResult.summaryText)
            }
            if let builtPath = buildResult.outputFrameworkPath {
                frameworkURL = URL(fileURLWithPath: builtPath, isDirectory: true)
            } else {
                frameworkURL = locateBuiltFrameworkBundle(projectId: projectId, projectDir: projectDir)
            }
        }
        guard let resolvedFW = frameworkURL else {
            throw LCStudioBuildError.noBuildArtifact("No compiled .framework bundle found. Switch Target Type to Dynamic Framework (.framework) and rebuild.")
        }
        let finalSettings = loadSettings(for: projectId)
        return try await lcRunOffMain {
            try LCStudioArtifactPackager.exportFrameworkZip(
                frameworkURL: resolvedFW,
                project: project,
                settings: finalSettings
            )
        }
    }

    private func exportDylibArtifact(projectId: String) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }
        let dylibURL = try await resolveOrBuildDylib(projectId: projectId)
        let settings = loadSettings(for: projectId)
        return try await lcRunOffMain {
            let fm = FileManager.default
            let safeName = LCStudioBundlePackager.sanitizeExportComponent(project.name, fallback: "StudioModule")
            let safeVer = LCStudioBundlePackager.sanitizeExportComponent(settings.marketingVersion, fallback: "1.0")
            let destURL = try lcExportArtifactFileURL(fileName: "\(safeName)-v\(safeVer).dylib", fileManager: fm)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: dylibURL, to: destURL)
            return destURL
        }
    }

    private func exportDebArtifact(projectId: String, rootless: Bool) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }
        let dylibURL = try await resolveOrBuildDylib(projectId: projectId)
        let settings = loadSettings(for: projectId)
        let assignBundleID = LCBuilderGlobalPreferences.shared.defaultModuleAssignBundleID
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let filterBundles = assignBundleID.isEmpty ? [] : [assignBundleID]
        return try await lcRunOffMain {
            try LCStudioArtifactPackager.exportDebPackage(
                dylibURL: dylibURL,
                project: project,
                settings: settings,
                rootless: rootless,
                filterBundleIdentifiers: filterBundles
            )
        }
    }

    private func resolveOrBuildDylib(projectId: String) async throws -> URL {
        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
        if let existing = locateBuiltDylib(projectId: projectId, projectDir: projectDir) {
            return existing
        }
        let buildResult = await build(projectId: projectId, launchMode: .buildOnly)
        guard buildResult.succeeded else {
            let firstErr = buildResult.diagnostics.first(where: { $0.severity == .error })?.message
            throw LCStudioBuildError.noBuildArtifact(firstErr ?? buildResult.summaryText)
        }
        if let path = buildResult.outputDylibPath, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        if let found = locateBuiltDylib(projectId: projectId, projectDir: projectDir) {
            return found
        }
        throw LCStudioBuildError.noBuildArtifact("No compiled .dylib found. Switch Target Type to LiveContainer Module (.dylib) and rebuild.")
    }

    private func locateBuiltDylib(projectId: String, projectDir: URL) -> URL? {
        let fm = FileManager.default
        if let lastPath = lastBuildByProject[projectId]?.outputDylibPath,
           fm.fileExists(atPath: lastPath) {
            return URL(fileURLWithPath: lastPath)
        }
        let buildDir = projectDir.appendingPathComponent(".build", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(at: buildDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        return items.first { $0.pathExtension.lowercased() == "dylib" && !$0.lastPathComponent.hasSuffix(".framework.dylib") }
    }

    private func locateBuiltFrameworkBundle(projectId: String, projectDir: URL) -> URL? {
        let fm = FileManager.default
        if let lastPath = lastBuildByProject[projectId]?.outputFrameworkPath {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: lastPath, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: lastPath, isDirectory: true)
            }
        }
        let buildDir = projectDir.appendingPathComponent(".build", isDirectory: true)
        guard let items = try? fm.contentsOfDirectory(
            at: buildDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return items.first { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return vals?.isDirectory == true && vals?.isSymbolicLink != true && url.lastPathComponent.hasSuffix(".framework")
        }
    }

    // MARK: - Project ZIP Export & Import

    func exportProjectZip(projectId: String) async throws -> URL {
        guard let project = LCStudioProjectStore.loadProject(id: projectId) else {
            throw LCStudioBuildError.projectNotFound(projectId)
        }
        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
        let scrubbedSettings: LCStudioBuildSettings = {
            var copy = loadSettings(for: projectId)
            copy.remoteBuilderToken = ""
            return copy
        }()

        return try await lcRunOffMain {
            let fm = FileManager.default
            guard fm.fileExists(atPath: projectDir.path) else {
                throw LCStudioBuildError.projectNotFound(projectId)
            }
            let safeName = LCStudioBundlePackager.sanitizeExportComponent(project.name, fallback: "StudioProject")
            let destURL = try lcExportArtifactFileURL(fileName: "\(safeName)-Project.zip", fileManager: fm)
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }

            let tempExportDir = fm.temporaryDirectory.appendingPathComponent("LCProjectExport-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: tempExportDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempExportDir) }

            let scrubbedSettingsURL = tempExportDir.appendingPathComponent("build-settings.json")
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(scrubbedSettings).write(to: scrubbedSettingsURL, options: .atomic)

            let mappings: [[String: Any]] = [
                [
                    "sourcePath": projectDir.path,
                    "archivePrefix": safeName,
                    "skipSymlinks": true,
                    "excludedNames": [
                        ".build", ".git", ".DS_Store", "__MACOSX", "build-settings.json",
                        ".venv", "node_modules", ".next", "__pycache__", ".vite", "dist"
                    ],
                ],
                [
                    "sourcePath": scrubbedSettingsURL.path,
                    "archivePrefix": "\(safeName)/build-settings.json",
                    "skipSymlinks": true,
                ],
            ]
            if let archiveError = LCCreateZipArchive(destURL.path, mappings) {
                try? fm.removeItem(at: destURL)
                throw LCStudioBuildError.packagingFailed(archiveError)
            }
            guard fm.fileExists(atPath: destURL.path) else {
                throw LCStudioBuildError.packagingFailed("Project ZIP archive was not created.")
            }
            return destURL
        }
    }

    func importProjectZip(from zipURL: URL) async throws -> LCStudioProjectInfo {
        let importedProject: LCStudioProjectInfo = try await lcRunOffMain {
            let didAccess = zipURL.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    zipURL.stopAccessingSecurityScopedResource()
                }
            }

            let fm = FileManager.default
            guard fm.fileExists(atPath: zipURL.path) else {
                throw LCStudioBuildError.importFailed("Selected ZIP file does not exist.")
            }

            let tempRoot = fm.temporaryDirectory.appendingPathComponent("LCProjectImport-\(UUID().uuidString)", isDirectory: true)
            let extractDir = tempRoot.appendingPathComponent("extracted", isDirectory: true)
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tempRoot) }

            if let extractError = LCExtractArchiveAtPath(
                zipURL.path,
                extractDir.path,
                [.skipUnsafeLinks, .normalizePermissions],
                nil
            ) {
                throw LCStudioBuildError.importFailed("Failed to extract ZIP archive: \(extractError)")
            }

            let sourceRoot = Self.unwrapSingleWrapperDirectory(at: extractDir, fileManager: fm)

            // Inspect optional project.json inside archive for metadata defaults.
            let importedManifestURL = sourceRoot.appendingPathComponent("project.json")
            let importedMeta = Self.decodeProjectInfo(at: importedManifestURL)

            let fallbackName: String = {
                let candidate = (sourceRoot == extractDir)
                    ? zipURL.deletingPathExtension().lastPathComponent
                    : sourceRoot.lastPathComponent
                let cleaned = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                return cleaned.isEmpty ? "Imported Studio App" : cleaned
            }()

            let projectName = importedMeta?.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? importedMeta!.name
                : fallbackName
            let bundleId = importedMeta?.bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? importedMeta!.bundleIdentifier
                : nil

            var newProject = try LCStudioProjectStore.createProject(
                name: projectName,
                bundleIdentifier: bundleId
            )
            let destProjectDir = LCStudioProjectStore.projectDirectory(id: newProject.id)

            do {
                try Self.populateImportedProject(
                    from: sourceRoot,
                    into: destProjectDir,
                    fileManager: fm
                )
            } catch {
                try? LCStudioProjectStore.deleteProject(id: newProject.id)
                throw error
            }

            if let importedMeta {
                if !importedMeta.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    newProject.sdkVersion = importedMeta.sdkVersion
                }
                if !importedMeta.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    newProject.minimumIOSVersion = importedMeta.minimumIOSVersion
                }
                newProject.updatedAt = Date()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                if let manifestData = try? encoder.encode(newProject) {
                    try? manifestData.write(to: destProjectDir.appendingPathComponent("project.json"), options: .atomic)
                }
            }

            return newProject
        }

        LCAgentSessionManager.shared.reloadAll()
        LCAgentSessionManager.shared.selectProject(id: importedProject.id)
        return importedProject
    }

    // MARK: - GitHub Repository Zipball Import

    func importProjectFromGitHub(
        repoURLString: String,
        branch: String? = "main",
        token: String? = nil
    ) async throws -> LCStudioProjectInfo {
        let parsed = try Self.parseGitHubRepository(repoURLString, defaultBranch: branch ?? "main")
        let trimmedToken = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let branchesToTry: [String]
        if parsed.branchExplicit || parsed.branch != "main" {
            branchesToTry = [parsed.branch]
        } else {
            branchesToTry = ["main", "master"]
        }

        var lastError: Error = LCStudioBuildError.importFailed("Unable to download repository archive.")

        for candidateBranch in branchesToTry {
            let encodedBranch = candidateBranch.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? candidateBranch
            let urlString: String
            if !trimmedToken.isEmpty {
                urlString = "https://api.github.com/repos/\(parsed.owner)/\(parsed.repo)/zipball/\(encodedBranch)"
            } else {
                urlString = "https://codeload.github.com/\(parsed.owner)/\(parsed.repo)/zip/refs/heads/\(encodedBranch)"
            }

            let validatedURL = try LCAgentEndpointValidator.validate(urlString)
            var request = URLRequest(url: validatedURL)
            request.httpMethod = "GET"
            request.timeoutInterval = 120
            request.setValue("LiveContainer-Studio", forHTTPHeaderField: "User-Agent")
            if !trimmedToken.isEmpty {
                request.setValue("Bearer \(trimmedToken)", forHTTPHeaderField: "Authorization")
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            }

            do {
                let (downloadedTempURL, response) = try await URLSession.shared.download(for: request)
                defer { try? FileManager.default.removeItem(at: downloadedTempURL) }

                guard let http = response as? HTTPURLResponse else {
                    throw LCStudioBuildError.importFailed("GitHub returned a non-HTTP response.")
                }
                if http.statusCode == 404 && candidateBranch != branchesToTry.last {
                    continue
                }
                guard (200...299).contains(http.statusCode) else {
                    throw LCStudioBuildError.importFailed("GitHub download failed with HTTP \(http.statusCode) for \(parsed.owner)/\(parsed.repo)@\(candidateBranch).")
                }

                let fileAttrs = try? FileManager.default.attributesOfItem(atPath: downloadedTempURL.path)
                let fileSize = (fileAttrs?[.size] as? NSNumber)?.int64Value ?? 0
                let maxZipBytes: Int64 = 128 * 1024 * 1024
                guard fileSize > 0, fileSize <= maxZipBytes else {
                    throw LCStudioBuildError.importFailed("GitHub archive size (\(fileSize) bytes) is outside allowed bounds.")
                }

                let namedTempZip = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(parsed.repo)-\(UUID().uuidString.prefix(8)).zip")
                try FileManager.default.moveItem(at: downloadedTempURL, to: namedTempZip)
                defer { try? FileManager.default.removeItem(at: namedTempZip) }

                return try await importProjectZip(from: namedTempZip)
            } catch {
                lastError = error
            }
        }

        throw lastError
    }

    // MARK: - Private Import & Parsing Helpers

    private struct ParsedGitHubRepo: Sendable {
        let owner: String
        let repo: String
        let branch: String
        let branchExplicit: Bool
    }

    private nonisolated static func parseGitHubRepository(
        _ input: String,
        defaultBranch: String
    ) throws -> ParsedGitHubRepo {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCStudioBuildError.invalidGitHubURL("Repository URL cannot be empty.")
        }

        let cleanDefaultBranch = defaultBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackBranch = cleanDefaultBranch.isEmpty ? "main" : cleanDefaultBranch

        let pathSegments: [String]
        if trimmed.contains("://") {
            guard let url = URL(string: trimmed),
                  let host = url.host?.lowercased(),
                  host == "github.com" || host == "www.github.com" else {
                throw LCStudioBuildError.invalidGitHubURL("Expected a github.com URL (e.g. https://github.com/owner/repo).")
            }
            pathSegments = url.path
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty }
        } else {
            let withoutHost = trimmed
                .replacingOccurrences(of: "github.com/", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            pathSegments = withoutHost
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty }
        }

        guard pathSegments.count >= 2 else {
            throw LCStudioBuildError.invalidGitHubURL("Could not parse owner/repo from '\(trimmed)'.")
        }

        let owner = pathSegments[0]
        var repo = pathSegments[1]
        if repo.hasSuffix(".git") {
            repo = String(repo.dropLast(4))
        }

        guard isValidGitHubToken(owner), isValidGitHubToken(repo) else {
            throw LCStudioBuildError.invalidGitHubURL("Invalid owner or repository name '\(owner)/\(repo)'.")
        }

        if pathSegments.count >= 4 && pathSegments[2] == "tree" {
            let urlBranch = pathSegments[3...].joined(separator: "/")
            if !urlBranch.isEmpty {
                return ParsedGitHubRepo(owner: owner, repo: repo, branch: urlBranch, branchExplicit: true)
            }
        }

        return ParsedGitHubRepo(
            owner: owner,
            repo: repo,
            branch: fallbackBranch,
            branchExplicit: fallbackBranch != "main"
        )
    }

    private nonisolated static func isValidGitHubToken(_ token: String) -> Bool {
        guard !token.isEmpty, token != ".", token != "..", !token.contains("..") else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return token.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private nonisolated static func unwrapSingleWrapperDirectory(at extractDir: URL, fileManager fm: FileManager) -> URL {
        guard let topItems = try? fm.contentsOfDirectory(
            at: extractDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return extractDir
        }

        let meaningful = topItems.filter { item in
            let name = item.lastPathComponent
            return name != "__MACOSX" && name != ".DS_Store"
        }

        if meaningful.count == 1,
           let only = meaningful.first,
           let vals = try? only.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
           vals.isDirectory == true,
           vals.isSymbolicLink != true {
            return only
        }
        return extractDir
    }

    private nonisolated static func decodeProjectInfo(at url: URL) -> LCStudioProjectInfo? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let isoDecoder = JSONDecoder()
        isoDecoder.dateDecodingStrategy = .iso8601
        if let info = try? isoDecoder.decode(LCStudioProjectInfo.self, from: data) {
            return info
        }
        return try? JSONDecoder().decode(LCStudioProjectInfo.self, from: data)
    }

    private nonisolated static func populateImportedProject(
        from sourceRoot: URL,
        into destProjectDir: URL,
        fileManager fm: FileManager
    ) throws {
        let canonicalSource = sourceRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let sourcePrefix = canonicalSource.hasSuffix("/") ? canonicalSource : canonicalSource + "/"

        let topItems = try fm.contentsOfDirectory(
            at: sourceRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )

        let hasImportedSwiftFiles: Bool = {
            guard let enumerator = fm.enumerator(
                at: sourceRoot,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsPackageDescendants]
            ) else { return false }
            for case let fileURL as URL in enumerator {
                let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if vals?.isSymbolicLink != true && vals?.isRegularFile == true && fileURL.pathExtension.lowercased() == "swift" {
                    return true
                }
            }
            return false
        }()

        // Replace starter scaffold sources/tests if the imported archive brings its own Swift files.
        if hasImportedSwiftFiles {
            let starterSources = destProjectDir.appendingPathComponent("Sources", isDirectory: true)
            let starterTests = destProjectDir.appendingPathComponent("Tests", isDirectory: true)
            try? fm.removeItem(at: starterSources)
            try? fm.removeItem(at: starterTests)
            try fm.createDirectory(at: starterSources, withIntermediateDirectories: true)
            try fm.createDirectory(at: starterTests, withIntermediateDirectories: true)
        }

        let hasSourcesFolder = topItems.contains { item in
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return item.lastPathComponent == "Sources" && vals?.isDirectory == true && vals?.isSymbolicLink != true
        }

        let skipNames: Set<String> = [
            ".build", ".git", "__MACOSX", ".DS_Store", "project.json",
            ".venv", "node_modules", ".next", "__pycache__", ".vite", "dist"
        ]

        for item in topItems {
            let name = item.lastPathComponent
            if skipNames.contains(name) { continue }

            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true { continue }

            let resolvedItem = item.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedItem.hasPrefix(sourcePrefix) else { continue }

            let destURL: URL
            if !hasSourcesFolder && vals?.isDirectory != true && item.pathExtension.lowercased() == "swift" {
                destURL = destProjectDir.appendingPathComponent("Sources", isDirectory: true).appendingPathComponent(name)
            } else {
                destURL = destProjectDir.appendingPathComponent(name, isDirectory: vals?.isDirectory == true)
            }

            if vals?.isDirectory == true {
                try copyDirectoryWithoutSymlinks(from: item, to: destURL, sourcePrefix: sourcePrefix, fileManager: fm)
            } else {
                try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: item, to: destURL)
            }
        }
    }

    private nonisolated static func copyDirectoryWithoutSymlinks(
        from sourceDir: URL,
        to destDir: URL,
        sourcePrefix: String,
        fileManager fm: FileManager
    ) throws {
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let children = try fm.contentsOfDirectory(
            at: sourceDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
        let nestedSkipNames: Set<String> = [
            ".DS_Store", ".git", ".build", "__MACOSX",
            ".venv", "node_modules", ".next", "__pycache__", ".vite", "dist"
        ]
        for child in children {
            let name = child.lastPathComponent
            if nestedSkipNames.contains(name) {
                continue
            }
            let vals = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if vals?.isSymbolicLink == true { continue }

            let resolved = child.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolved.hasPrefix(sourcePrefix) else { continue }

            let target = destDir.appendingPathComponent(name, isDirectory: vals?.isDirectory == true)
            if vals?.isDirectory == true {
                try copyDirectoryWithoutSymlinks(from: child, to: target, sourcePrefix: sourcePrefix, fileManager: fm)
            } else {
                if fm.fileExists(atPath: target.path) {
                    try fm.removeItem(at: target)
                }
                try fm.copyItem(at: child, to: target)
            }
        }
    }
}
