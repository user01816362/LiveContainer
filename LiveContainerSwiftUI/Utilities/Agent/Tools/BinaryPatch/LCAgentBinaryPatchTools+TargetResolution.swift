//
//  LCAgentBinaryPatchTools+TargetResolution.swift
//  LiveContainerSwiftUI
//
//  Target resolution, installed-app lookup/unlocking, and sandbox containment
//  helpers for `LCAgentBinaryPatchTools`.
//

import Foundation

extension LCAgentBinaryPatchTools {
    // MARK: - Target Resolution & Sandbox Containment

    struct ResolvedInstalledAppInfo: Sendable {
        let displayName: String
        let bundleId: String
        let bundlePath: String
        let relativeBundlePath: String?
        let moduleFolder: String?
    }

    struct ResolvedInspectTarget: Sendable {
        let displayLabel: String
        let binaryURL: URL
        let binaryRelativePath: String?
        let tempCleanupURL: URL?

        func cleanup() {
            if let tempCleanupURL {
                LCPackageStagingManager.unregisterActiveSession(tempCleanupURL.lastPathComponent)
                try? FileManager.default.removeItem(at: tempCleanupURL)
            }
        }
    }

    struct ResolvedMutableTarget: Sendable {
        let displayLabel: String
        let binaryURL: URL
        let appBundleURL: URL?
        let installedApp: ResolvedInstalledAppInfo?
    }

    struct StagedRepackSource: Sendable {
        let session: LCPackageStagingSession
        let sourceLabel: String
    }

    static func resolveInspectableBinaryTarget(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> ResolvedInspectTarget {
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let relPath = args["binary_relative_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRelPath = (relPath?.isEmpty == false) ? relPath : nil

        if !sourcePath.isEmpty {
            let resolvedURL = try resolveAllowedLocalPath(sourcePath, preferModules: false)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                throw LCBinaryPatchError.fileNotFound("Path not found: '\(sourcePath)'.")
            }
            try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)

            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                await emitProgress(progressHandler, stage: "Extracting", detail: "Extracting \(resolvedURL.lastPathComponent) for inspection…")
                return try await lcRunOffMain { () throws -> ResolvedInspectTarget in
                    let fm = FileManager.default
                    let tempDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)
                    do {
                        if let extractError = LCExtractArchiveAtPath(resolvedURL.path, tempDir.path, .normalizePermissions, nil) {
                            throw LCBinaryPatchError.ioFailed("Failed to extract IPA '\(resolvedURL.lastPathComponent)': \(extractError)")
                        }
                        let appURL = try locateAppBundleInExtractedIPA(rootDir: tempDir, fileManager: fm)
                        let binURL = try resolveBinaryInsideBundle(bundleURL: appURL, relativePath: normalizedRelPath)
                        return ResolvedInspectTarget(
                            displayLabel: "\(resolvedURL.lastPathComponent)/\(appURL.lastPathComponent)",
                            binaryURL: binURL,
                            binaryRelativePath: normalizedRelPath ?? binURL.lastPathComponent,
                            tempCleanupURL: tempDir
                        )
                    } catch {
                        LCPackageStagingManager.unregisterActiveSession(tempDir.lastPathComponent)
                        try? fm.removeItem(at: tempDir)
                        throw error
                    }
                }
            }

            if isDir.boolValue {
                let binURL = try resolveBinaryInsideBundle(bundleURL: resolvedURL, relativePath: normalizedRelPath)
                return ResolvedInspectTarget(
                    displayLabel: resolvedURL.lastPathComponent,
                    binaryURL: binURL,
                    binaryRelativePath: normalizedRelPath ?? binURL.lastPathComponent,
                    tempCleanupURL: nil
                )
            }

            return ResolvedInspectTarget(
                displayLabel: resolvedURL.lastPathComponent,
                binaryURL: resolvedURL,
                binaryRelativePath: nil,
                tempCleanupURL: nil
            )
        }

        let app = try await lookupInstalledApp(bundleId: bundleId, name: name)
        let bundleURL = URL(fileURLWithPath: app.bundlePath, isDirectory: true)
        let binURL = try resolveBinaryInsideBundle(bundleURL: bundleURL, relativePath: normalizedRelPath)
        return ResolvedInspectTarget(
            displayLabel: "\(app.displayName) (\(app.bundleId))",
            binaryURL: binURL,
            binaryRelativePath: normalizedRelPath ?? binURL.lastPathComponent,
            tempCleanupURL: nil
        )
    }

    static func resolvePatchableBinaryTarget(args: [String: LCJSONValue]) async throws -> ResolvedMutableTarget {
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let relPath = args["binary_relative_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedRelPath = (relPath?.isEmpty == false) ? relPath : nil

        if !sourcePath.isEmpty {
            let resolvedURL = try resolveAllowedLocalPath(sourcePath, preferModules: false)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                throw LCBinaryPatchError.fileNotFound("Path not found: '\(sourcePath)'.")
            }
            try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)

            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                throw LCBinaryPatchError.invalidArgument(
                    "Cannot patch an .ipa archive directly with binary_patch_macho. Use ipa_repack_and_sign with source_path + binary_patches instead."
                )
            }

            if isDir.boolValue {
                let binURL = try resolveBinaryInsideBundle(bundleURL: resolvedURL, relativePath: normalizedRelPath)
                var matchingInstalledApp = await findInstalledAppContaining(url: binURL)
                if matchingInstalledApp == nil {
                    matchingInstalledApp = await findInstalledAppContaining(url: resolvedURL)
                }
                if matchingInstalledApp != nil {
                    try await requireUnlockedIfPathInsideInstalledApp(binURL)
                }
                return ResolvedMutableTarget(
                    displayLabel: matchingInstalledApp.map { "\($0.displayName) (\($0.bundleId))" } ?? resolvedURL.lastPathComponent,
                    binaryURL: binURL,
                    appBundleURL: matchingInstalledApp.map { URL(fileURLWithPath: $0.bundlePath, isDirectory: true) } ?? (ext == "app" ? resolvedURL : nil),
                    installedApp: matchingInstalledApp
                )
            }

            let matchingInstalledApp = await findInstalledAppContaining(url: resolvedURL)
            if matchingInstalledApp != nil {
                try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)
            }
            return ResolvedMutableTarget(
                displayLabel: matchingInstalledApp.map { "\($0.displayName) (\($0.bundleId))" } ?? resolvedURL.lastPathComponent,
                binaryURL: resolvedURL,
                appBundleURL: matchingInstalledApp.map { URL(fileURLWithPath: $0.bundlePath, isDirectory: true) },
                installedApp: matchingInstalledApp
            )
        }

        let app = try await lookupInstalledApp(bundleId: bundleId, name: name)
        let bundleURL = URL(fileURLWithPath: app.bundlePath, isDirectory: true)
        let binURL = try resolveBinaryInsideBundle(bundleURL: bundleURL, relativePath: normalizedRelPath)
        return ResolvedMutableTarget(
            displayLabel: "\(app.displayName) (\(app.bundleId))",
            binaryURL: binURL,
            appBundleURL: bundleURL,
            installedApp: app
        )
    }

    static func stageSourceForRepack(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> StagedRepackSource {
        let sourcePath = args["source_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if !sourcePath.isEmpty {
            let resolvedURL = try resolveAllowedLocalPath(sourcePath, preferModules: false)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDir) else {
                throw LCBinaryPatchError.fileNotFound("Source path not found: '\(sourcePath)'.")
            }
            try await requireUnlockedIfPathInsideInstalledApp(resolvedURL)

            let ext = resolvedURL.pathExtension.lowercased()
            if !isDir.boolValue && (ext == "ipa" || ext == "tipa") {
                let session = try await stageIPAOnMainActor(at: resolvedURL, progressHandler: progressHandler)
                return StagedRepackSource(session: session, sourceLabel: resolvedURL.lastPathComponent)
            }

            if isDir.boolValue && ext == "app" {
                let session = try await lcRunOffMain { () throws -> LCPackageStagingSession in
                    let fm = FileManager.default
                    let sessionDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)
                    do {
                        let cleanName = LCPackageStagingManager.sanitizedStem(resolvedURL.deletingPathExtension().lastPathComponent)
                        let stagedAppURL = sessionDir.appendingPathComponent("\(cleanName).app", isDirectory: true)
                        try fm.copyItem(at: resolvedURL, to: stagedAppURL)
                        try lcSanitizeStagedAppBundle(at: stagedAppURL, unpatchExecutables: true, fileManager: fm)
                        return LCPackageStagingSession(
                            mode: .standaloneExport,
                            stagingRootURL: sessionDir,
                            stagedAppURL: stagedAppURL
                        )
                    } catch {
                        LCPackageStagingManager.unregisterActiveSession(sessionDir.lastPathComponent)
                        try? fm.removeItem(at: sessionDir)
                        throw error
                    }
                }
                return StagedRepackSource(session: session, sourceLabel: resolvedURL.lastPathComponent)
            }

            throw LCBinaryPatchError.invalidArgument(
                "ipa_repack_and_sign requires source_path to be an .ipa, .tipa, or .app bundle (got '\(resolvedURL.lastPathComponent)')."
            )
        }

        let app = try await lookupInstalledApp(bundleId: bundleId, name: name)
        let session = try await LCPackageStagingManager.stageInstalledApp(
            bundlePath: app.bundlePath,
            displayName: app.displayName,
            moduleFolder: app.moduleFolder
        )
        return StagedRepackSource(session: session, sourceLabel: "\(app.displayName) (\(app.bundleId))")
    }

    @MainActor
    private static func stageIPAOnMainActor(
        at ipaURL: URL,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async throws -> LCPackageStagingSession {
        try await LCAppInstaller.stageIPA(
            at: ipaURL,
            sourceIPAURLToDeleteOnFinish: nil
        ) { _, stage in
            progressHandler?("Staging IPA", stage)
        }
    }

    @MainActor
    static func lookupInstalledApp(bundleId: String, name: String) async throws -> ResolvedInstalledAppInfo {
        guard !bundleId.isEmpty || !name.isEmpty else {
            throw LCBinaryPatchError.invalidArgument(
                "Provide either 'bundle_id', 'name', or 'source_path' to identify the target binary/app."
            )
        }
        let model = DataManager.shared.model
        guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
            throw LCBinaryPatchError.fileNotFound(
                "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample)"
            )
        }
        try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
            throw LCBinaryPatchError.fileNotFound("Installed app '\(app.displayName)' has no valid .app bundle path on disk.")
        }
        return ResolvedInstalledAppInfo(
            displayName: app.appInfo.displayName() ?? app.displayName,
            bundleId: app.bundleIdentifier,
            bundlePath: bundlePath,
            relativeBundlePath: app.appInfo.relativeBundlePath,
            moduleFolder: app.appInfo.moduleFolder
        )
    }

    /// Prompts for unlock if `url` resolves inside an installed LiveContainer `.app` bundle.
    static func requireUnlockedIfPathInsideInstalledApp(_ url: URL) async throws {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL.path
        let bundleRoots = [LCPath.bundlePath, LCPath.lcGroupBundlePath].map { root -> String in
            let p = root.resolvingSymlinksInPath().standardizedFileURL.path
            return p.hasSuffix("/") ? p : p + "/"
        }
        guard bundleRoots.contains(where: { canonical.hasPrefix($0) }) else {
            return
        }
        try await unlockInstalledAppContaining(canonicalPath: canonical)
    }

    @MainActor
    private static func findInstalledAppContaining(url: URL) -> ResolvedInstalledAppInfo? {
        let canonicalPath = url.resolvingSymlinksInPath().standardizedFileURL.path
        let model = DataManager.shared.model
        let allApps = model.apps + model.arm32EmuApps + model.hiddenApps
        for app in allApps {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else { continue }
            let canonicalBundle = URL(fileURLWithPath: bundlePath, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            let bundlePrefix = canonicalBundle.hasSuffix("/") ? canonicalBundle : canonicalBundle + "/"
            if canonicalPath == canonicalBundle || canonicalPath.hasPrefix(bundlePrefix) {
                return ResolvedInstalledAppInfo(
                    displayName: app.appInfo.displayName() ?? app.displayName,
                    bundleId: app.bundleIdentifier,
                    bundlePath: bundlePath,
                    relativeBundlePath: app.appInfo.relativeBundlePath,
                    moduleFolder: app.appInfo.moduleFolder
                )
            }
        }
        return nil
    }

    @MainActor
    private static func unlockInstalledAppContaining(canonicalPath: String) async throws {
        let model = DataManager.shared.model
        let allApps = model.apps + model.arm32EmuApps + model.hiddenApps
        for app in allApps {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else { continue }
            let canonicalBundle = URL(fileURLWithPath: bundlePath, isDirectory: true)
                .resolvingSymlinksInPath()
                .standardizedFileURL
                .path
            let bundlePrefix = canonicalBundle.hasSuffix("/") ? canonicalBundle : canonicalBundle + "/"
            if canonicalPath == canonicalBundle || canonicalPath.hasPrefix(bundlePrefix) {
                try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
                return
            }
        }
    }

    @MainActor
    static func validateInstalledAppReadyForMutation(bundleId: String, relativeBundlePath: String?) throws {
        let model = DataManager.shared.model
        if let app = findInstalledAppByIdentity(in: model, bundleId: bundleId, relativeBundlePath: relativeBundlePath) {
            try app.validateCanModifyBundleMetadata()
        }
    }

    @MainActor
    static func resignInstalledApp(bundleId: String, relativeBundlePath: String?) async throws {
        let model = DataManager.shared.model
        guard let app = findInstalledAppByIdentity(in: model, bundleId: bundleId, relativeBundlePath: relativeBundlePath) else {
            throw LCBinaryPatchError.fileNotFound("Unable to re-locate installed app '\(bundleId)' for re-signing.")
        }
        try await app.forceResign()
    }

    @MainActor
    private static func findInstalledAppByIdentity(
        in model: SharedModel,
        bundleId: String,
        relativeBundlePath: String?
    ) -> LCAppModel? {
        let candidates = allInstalledApps(in: model)
        if let rel = relativeBundlePath, !rel.isEmpty,
           let byPath = candidates.first(where: { $0.appInfo.relativeBundlePath == rel }) {
            return byPath
        }
        return candidates.first(where: { $0.bundleIdentifier == bundleId })
    }

    @MainActor
    private static func allInstalledApps(in model: SharedModel) -> [LCAppModel] {
        var seen = Set<ObjectIdentifier>()
        var candidates: [LCAppModel] = []
        for app in model.apps where seen.insert(ObjectIdentifier(app)).inserted {
            candidates.append(app)
        }
        for app in model.arm32EmuApps where seen.insert(ObjectIdentifier(app)).inserted {
            candidates.append(app)
        }
        if model.isHiddenAppUnlocked {
            for app in model.hiddenApps where seen.insert(ObjectIdentifier(app)).inserted {
                candidates.append(app)
            }
        }
        return candidates
    }

    @MainActor
    private static func findInstalledApp(in model: SharedModel, bundleId: String, name: String) -> LCAppModel? {
        let candidates = allInstalledApps(in: model)
        if !bundleId.isEmpty {
            if let exact = candidates.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame }) {
                return exact
            }
            if let pathMatch = candidates.first(where: { $0.appInfo.relativeBundlePath?.caseInsensitiveCompare(bundleId) == .orderedSame }) {
                return pathMatch
            }
            let normalizedQuery = bundleId.hasSuffix(".app") ? String(bundleId.dropLast(4)) : bundleId
            if let folderMatch = candidates.first(where: { app in
                guard let rel = app.appInfo.relativeBundlePath else { return false }
                let stripped = rel.hasSuffix(".app") ? String(rel.dropLast(4)) : rel
                return stripped.caseInsensitiveCompare(normalizedQuery) == .orderedSame
            }) {
                return folderMatch
            }
            if let partial = candidates.first(where: { $0.bundleIdentifier.localizedCaseInsensitiveContains(bundleId) }) {
                return partial
            }
        }
        if !name.isEmpty {
            if let exact = candidates.first(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) {
                return exact
            }
            if let partial = candidates.first(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                return partial
            }
            if let bundleMatch = candidates.first(where: {
                $0.bundleIdentifier.caseInsensitiveCompare(name) == .orderedSame
                    || $0.bundleIdentifier.localizedCaseInsensitiveContains(name)
            }) {
                return bundleMatch
            }
        }
        return nil
    }

    /// Enforces strict canonical path containment within LiveContainer's allowed roots:
    /// `Documents/`, `Modules/`, `StudioProjects/`, `AppGroup/`, and `tmp/`.
    static func resolveAllowedLocalPath(_ rawPath: String, preferModules: Bool) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              !trimmed.hasPrefix("~") else {
            throw LCBinaryPatchError.unsafePath("Blocked unsafe path: '\(rawPath)'.")
        }

        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory
        let allowedRoots: [URL] = [
            LCPath.docPath,
            LCPath.modulePath,
            LCPath.studioProjectsPath,
            LCPath.lcGroupDocPath,
            LCPath.lcGroupModulePath,
            tempRoot
        ]
        let canonicalRoots = allowedRoots.map { url -> String in
            let p = url.resolvingSymlinksInPath().standardizedFileURL.path
            return p.hasSuffix("/") ? p : p + "/"
        }

        func verifyCanonicalContainment(_ candidateURL: URL) throws -> URL {
            let resolved = candidateURL.resolvingSymlinksInPath().standardizedFileURL
            let path = resolved.path
            for rootPrefix in canonicalRoots {
                let rootNoSlash = String(rootPrefix.dropLast())
                if path == rootNoSlash || path.hasPrefix(rootPrefix) {
                    return resolved
                }
            }
            throw LCBinaryPatchError.unsafePath(
                "Path '\(rawPath)' resolves outside allowed LiveContainer directories (Documents/, Modules/, StudioProjects/, AppGroup/, tmp/)."
            )
        }

        // Reject any '..' traversal component up-front.
        let pathComponents = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if pathComponents.contains("..") {
            throw LCBinaryPatchError.unsafePath("Path traversal ('..') is not allowed: '\(rawPath)'.")
        }

        if trimmed.hasPrefix("/") {
            let url = URL(fileURLWithPath: trimmed)
            return try verifyCanonicalContainment(url)
        }

        // Friendly root prefixes.
        let prefixMappings: [(prefix: String, roots: [URL])] = [
            ("Documents/", [LCPath.docPath]),
            ("PatchedIPAs/", [LCPath.docPath.appendingPathComponent(patchedIPAsFolderName, isDirectory: true)]),
            ("Modules/", [LCPath.modulePath, LCPath.lcGroupModulePath]),
            ("Tweaks/", [LCPath.modulePath, LCPath.lcGroupModulePath]),
            ("StudioProjects/", [LCPath.studioProjectsPath]),
            ("AppGroup/", [LCPath.lcGroupDocPath]),
            ("tmp/", [tempRoot])
        ]

        for mapping in prefixMappings {
            if trimmed.hasPrefix(mapping.prefix) {
                let sub = String(trimmed.dropFirst(mapping.prefix.count))
                guard !sub.isEmpty else {
                    throw LCBinaryPatchError.unsafePath("Path must point to a file or bundle inside \(mapping.prefix).")
                }
                for root in mapping.roots {
                    let candidate = root.appendingPathComponent(sub)
                    if fm.fileExists(atPath: candidate.path) {
                        return try verifyCanonicalContainment(candidate)
                    }
                }
                // Validate containment even if missing so callers get a clean "not found" rather than silent escape.
                return try verifyCanonicalContainment(mapping.roots[0].appendingPathComponent(sub))
            }
        }

        // Bare relative path: search allowed directories in deterministic priority order.
        let searchOrder: [URL] = preferModules
            ? [LCPath.modulePath, LCPath.lcGroupModulePath, LCPath.docPath, LCPath.studioProjectsPath, LCPath.lcGroupDocPath, tempRoot]
            : [LCPath.docPath, LCPath.docPath.appendingPathComponent(patchedIPAsFolderName, isDirectory: true), LCPath.modulePath, LCPath.lcGroupModulePath, LCPath.studioProjectsPath, LCPath.lcGroupDocPath, tempRoot]

        for root in searchOrder {
            let candidate = root.appendingPathComponent(trimmed)
            if fm.fileExists(atPath: candidate.path) {
                return try verifyCanonicalContainment(candidate)
            }
        }

        return try verifyCanonicalContainment(searchOrder[0].appendingPathComponent(trimmed))
    }

    static func resolveBinaryInsideBundle(bundleURL: URL, relativePath: String?) throws -> URL {
        let fm = FileManager.default
        let canonicalBundle = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let bundlePrefix = canonicalBundle.path.hasSuffix("/") ? canonicalBundle.path : canonicalBundle.path + "/"

        guard let relativePath, !relativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            guard let mainExec = LCBoundedFileReader.resolveMachOExecutableURL(for: canonicalBundle) else {
                throw LCBinaryPatchError.fileNotFound("Unable to locate main Mach-O executable inside '\(canonicalBundle.lastPathComponent)'.")
            }
            let resolvedMain = mainExec.resolvingSymlinksInPath().standardizedFileURL
            guard resolvedMain.path.hasPrefix(bundlePrefix) else {
                throw LCBinaryPatchError.unsafePath("Main executable escapes bundle directory.")
            }
            return resolvedMain
        }

        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCBinaryPatchError.unsafePath("Unsafe binary_relative_path: '\(relativePath)'.")
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw LCBinaryPatchError.unsafePath("Unsafe binary_relative_path: '\(relativePath)'.")
        }

        var cursor = canonicalBundle
        for comp in components {
            cursor.appendPathComponent(comp)
            if let values = try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw LCBinaryPatchError.unsafePath("Symlink component blocked in binary_relative_path: '\(relativePath)'.")
            }
        }

        let resolved = cursor.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(bundlePrefix) else {
            throw LCBinaryPatchError.unsafePath("binary_relative_path escapes bundle: '\(relativePath)'.")
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolved.path, isDirectory: &isDir) else {
            throw LCBinaryPatchError.fileNotFound("Binary not found at '\(relativePath)' inside '\(canonicalBundle.lastPathComponent)'.")
        }
        if isDir.boolValue {
            guard let resolvedExec = LCBoundedFileReader.resolveMachOExecutableURL(for: resolved) else {
                throw LCBinaryPatchError.fileNotFound("Directory '\(relativePath)' does not contain a Mach-O executable.")
            }
            let canonicalExec = resolvedExec.resolvingSymlinksInPath().standardizedFileURL
            guard canonicalExec.path.hasPrefix(bundlePrefix) else {
                throw LCBinaryPatchError.unsafePath("Resolved executable escapes bundle: '\(relativePath)'.")
            }
            return canonicalExec
        }
        return resolved
    }

    static func resolveSafeSingleFileInsideDirectory(rootURL: URL, filename: String) throws -> URL {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCBinaryPatchError.unsafePath("Invalid filename: '\(filename)'.")
        }

        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = canonicalRoot.path.hasSuffix("/") ? canonicalRoot.path : canonicalRoot.path + "/"
        let candidate = canonicalRoot.appendingPathComponent(trimmed)
        if let vals = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey]),
           vals.isSymbolicLink == true {
            throw LCBinaryPatchError.unsafePath("Refusing to operate on symbolic link: '\(filename)'.")
        }
        let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(rootPrefix) else {
            throw LCBinaryPatchError.unsafePath("Filename resolves outside target directory: '\(filename)'.")
        }
        return resolved
    }

    static func locateAppBundleInExtractedIPA(rootDir: URL, fileManager fm: FileManager) throws -> URL {
        let directPayload = rootDir.appendingPathComponent("Payload", isDirectory: true)
        let payloadDir: URL
        if fm.fileExists(atPath: directPayload.path) {
            payloadDir = directPayload
        } else {
            let topItems = (try? fm.contentsOfDirectory(
                at: rootDir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            let candidates = topItems.filter { item in
                item.lastPathComponent != "__MACOSX"
                    && ((try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)
                    && fm.fileExists(atPath: item.appendingPathComponent("Payload", isDirectory: true).path)
            }
            guard candidates.count == 1, let rescued = candidates.first else {
                throw LCBinaryPatchError.fileNotFound("No Payload/*.app bundle found inside IPA archive.")
            }
            payloadDir = rescued.appendingPathComponent("Payload", isDirectory: true)
        }

        let payloadItems = try fm.contentsOfDirectory(
            at: payloadDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        )
        guard let appURL = payloadItems.first(where: { item in
            let name = item.lastPathComponent
            let vals = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return !name.hasPrefix("._")
                && name.hasSuffix(".app")
                && vals?.isDirectory == true
                && vals?.isSymbolicLink != true
        }) else {
            throw LCBinaryPatchError.fileNotFound("No .app bundle found inside Payload/.")
        }
        return appURL
    }
}
