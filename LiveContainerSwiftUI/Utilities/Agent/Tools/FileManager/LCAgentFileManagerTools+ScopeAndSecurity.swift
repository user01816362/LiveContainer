//
//  LCAgentFileManagerTools+ScopeAndSecurity.swift
//  LiveContainerSwiftUI
//
//  Scope resolution, canonical containment, credential/protected-file and
//  locked-app/container-UUID guards, post-mutation store refresh, and
//  formatting helpers for `LCAgentFileManagerTools`.
//

import CryptoKit
import Foundation

extension LCAgentFileManagerTools {
    // MARK: - Scope Resolution

    @MainActor
    static func resolveScope(
        args: [String: LCJSONValue],
        activeProjectId: String?,
        isDestination: Bool,
        ensureExists: Bool
    ) async -> Resolution<ResolvedScope> {
        let rawScope: String
        if isDestination {
            let explicitDst = trimmedArg(args, "destination_scope").lowercased()
            let fallbackSrc = trimmedArg(args, "scope").lowercased()
            rawScope = explicitDst.isEmpty ? (fallbackSrc.isEmpty ? "documents" : fallbackSrc) : explicitDst
        } else {
            let explicit = trimmedArg(args, "scope").lowercased()
            rawScope = explicit.isEmpty ? "documents" : explicit
        }

        guard let kind = ScopeKind(rawValue: rawScope) else {
            return .failure(errorOutcome("Invalid scope '\(rawScope)'. Allowed scopes: documents, app_group, app_data, studio, modules, tmp."))
        }

        let fm = FileManager.default
        switch kind {
        case .documents:
            let root = LCPath.docPath
            if ensureExists { try? fm.createDirectory(at: root, withIntermediateDirectories: true) }
            return .success(ResolvedScope(kind: .documents, rootURL: root, label: "LiveContainer Documents", studioProjectId: nil, stopAccess: {}))

        case .appGroup:
            let root = LCPath.lcGroupDocPath
            if ensureExists { try? fm.createDirectory(at: root, withIntermediateDirectories: true) }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(errorOutcome("LiveContainer App Group directory does not exist on disk."))
            }
            return .success(ResolvedScope(kind: .appGroup, rootURL: root, label: "LiveContainer App Group", studioProjectId: nil, stopAccess: {}))

        case .modules:
            let root = LCPath.modulePath
            if ensureExists { try? fm.createDirectory(at: root, withIntermediateDirectories: true) }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(errorOutcome("LiveContainer Modules directory does not exist on disk."))
            }
            return .success(ResolvedScope(kind: .modules, rootURL: root, label: "LiveContainer Modules", studioProjectId: nil, stopAccess: {}))

        case .tmp:
            let root = fm.temporaryDirectory
            if ensureExists { try? fm.createDirectory(at: root, withIntermediateDirectories: true) }
            return .success(ResolvedScope(kind: .tmp, rootURL: root, label: "LiveContainer Temporary Directory", studioProjectId: nil, stopAccess: {}))

        case .studio:
            let requestedId: String
            if isDestination {
                let dstId = trimmedArg(args, "destination_project_id")
                requestedId = dstId.isEmpty ? trimmedArg(args, "project_id") : dstId
            } else {
                requestedId = trimmedArg(args, "project_id")
            }
            let resolvedId = requestedId.isEmpty ? (activeProjectId ?? "") : requestedId
            guard !resolvedId.isEmpty else {
                return .failure(errorOutcome("No Studio project_id provided and no active Studio project is selected."))
            }
            guard let project = LCStudioProjectStore.loadProject(id: resolvedId) else {
                return .failure(errorOutcome("Studio project '\(resolvedId)' was not found."))
            }
            let dir = LCStudioProjectStore.projectDirectory(id: project.id)
            return .success(ResolvedScope(
                kind: .studio,
                rootURL: dir,
                label: "Studio project '\(project.name)' [\(project.id)]",
                studioProjectId: project.id,
                stopAccess: {}
            ))

        case .appData:
            let bundleId: String
            let name: String
            let containerQuery: String
            if isDestination {
                let dstBundle = trimmedArg(args, "destination_bundle_id")
                let dstName = trimmedArg(args, "destination_name")
                let dstContainer = trimmedArg(args, "destination_container_folder_name")
                bundleId = dstBundle.isEmpty ? trimmedArg(args, "bundle_id") : dstBundle
                name = dstName.isEmpty ? trimmedArg(args, "name") : dstName
                containerQuery = dstContainer.isEmpty ? trimmedArg(args, "container_folder_name") : dstContainer
            } else {
                bundleId = trimmedArg(args, "bundle_id")
                name = trimmedArg(args, "name")
                containerQuery = trimmedArg(args, "container_folder_name")
            }

            guard !bundleId.isEmpty || !name.isEmpty else {
                return .failure(errorOutcome("Provide 'bundle_id' or 'name' when using scope='app_data'."))
            }

            let model = DataManager.shared.model
            guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
                return .failure(errorOutcome("Installed app not found for bundle_id='\(bundleId)' name='\(name)'. Available: \(sample)"))
            }

            do {
                try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
            } catch {
                return .failure(errorOutcome(error.localizedDescription))
            }

            let displayName = app.appInfo.displayName() ?? app.displayName
            let selectedContainer: LCContainer?
            if !containerQuery.isEmpty {
                let matched = app.uiContainers.first(where: { $0.folderName.caseInsensitiveCompare(containerQuery) == .orderedSame })
                    ?? app.uiContainers.first(where: { $0.name.caseInsensitiveCompare(containerQuery) == .orderedSame })
                guard let matched else {
                    let available = app.uiContainers.map { "\($0.name)[\($0.folderName)]" }.joined(separator: ", ")
                    return .failure(errorOutcome("Data container '\(containerQuery)' not found for '\(displayName)'. Available: \(available.isEmpty ? "(none)" : available)"))
                }
                selectedContainer = matched
            } else {
                selectedContainer = app.uiSelectedContainer ?? app.uiContainers.first
            }

            if let container = selectedContainer {
                do {
                    let accessed = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: accessed.url.path, isDirectory: &isDir), isDir.boolValue else {
                        accessed.stopAccess()
                        return .failure(errorOutcome("Data container '\(container.name)' [\(container.folderName)] for '\(displayName)' does not exist on disk yet."))
                    }
                    return .success(ResolvedScope(
                        kind: .appData,
                        rootURL: accessed.url,
                        label: "app_data '\(displayName)' [\(container.folderName)]",
                        studioProjectId: nil,
                        stopAccess: accessed.stopAccess
                    ))
                } catch {
                    return .failure(errorOutcome("Failed to access data container '\(container.name)': \(error.localizedDescription)"))
                }
            }

            if let folderName = (app.uiDefaultDataFolder ?? app.appInfo.dataUUID)?.trimmingCharacters(in: .whitespacesAndNewlines),
               isSafeSingleComponent(folderName) {
                let primaryBase = app.uiIsShared ? LCPath.lcGroupDataPath : LCPath.dataPath
                let fallbackBase = app.uiIsShared ? LCPath.dataPath : LCPath.lcGroupDataPath
                for base in [primaryBase, fallbackBase] {
                    let candidate = base.appendingPathComponent(folderName, isDirectory: true)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                        return .success(ResolvedScope(
                            kind: .appData,
                            rootURL: candidate,
                            label: "app_data '\(displayName)' [\(folderName)]",
                            studioProjectId: nil,
                            stopAccess: {}
                        ))
                    }
                }
            }

            return .failure(errorOutcome("Installed app '\(displayName)' (\(app.bundleIdentifier)) has no active data container on disk yet."))
        }
    }

    // MARK: - Canonical Containment & Security Guardrails

    private enum GuardError: LocalizedError {
        case blocked(String)
        var errorDescription: String? {
            switch self {
            case .blocked(let msg): return msg
            }
        }
    }

    /// Component-by-component canonical containment & symlink escape rejection.
    static func resolveSafePath(
        rootURL: URL,
        relativePath: String,
        allowEmpty: Bool
    ) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw GuardError.blocked("Scope root directory does not exist on disk.")
        }

        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        var trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "." || trimmed == "/" {
            trimmed = ""
        }
        while trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }

        if trimmed.isEmpty {
            if allowEmpty {
                return canonicalRootURL
            }
            throw GuardError.blocked("Relative path must not be empty.")
        }

        guard !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw GuardError.blocked("Blocked unsafe path: '\(relativePath)'.")
        }

        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw GuardError.blocked("Blocked unsafe path: '\(relativePath)'.")
        }
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw GuardError.blocked("Blocked path traversal component in '\(relativePath)'.")
            }
        }

        var cursorURL = canonicalRootURL
        for comp in components {
            cursorURL.appendPathComponent(comp)
            // Check symlink key unconditionally so broken/dangling symlinks are also rejected.
            if let vals = try? cursorURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               vals.isSymbolicLink == true {
                throw GuardError.blocked("Blocked symlink traversal at '\(comp)' in '\(relativePath)'.")
            }
            if fm.fileExists(atPath: cursorURL.path) {
                let resolvedStep = cursorURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw GuardError.blocked("Blocked symlink escape outside scope root for '\(relativePath)'.")
                }
            }
        }

        let finalURL = cursorURL.standardizedFileURL
        guard finalURL.path.hasPrefix(rootPrefix) else {
            throw GuardError.blocked("Blocked out-of-sandbox path: '\(relativePath)'.")
        }
        if fm.fileExists(atPath: finalURL.path) {
            let resolvedFinal = finalURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard resolvedFinal.hasPrefix(rootPrefix) else {
                throw GuardError.blocked("Blocked symlink escape outside scope root for '\(relativePath)'.")
            }
        }
        return finalURL
    }

    static func isBlockedCredentialFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        if ext == "p12" || ext == "pfx" {
            return true
        }
        return lower == "pass.txt"
            || lower.hasPrefix("certpassword")
            || lower.hasPrefix("cert_password")
            || lower.hasPrefix("certificatepassword")
    }

    static func validateReadableTarget(url: URL, relPath: String) throws {
        if isBlockedCredentialFileName(url.lastPathComponent) {
            throw GuardError.blocked("Blocked: signing credential file '\(relPath)' cannot be accessed.")
        }
        let comps = relPath.split(separator: "/").map(String.init)
        if comps.contains(where: { isBlockedCredentialFileName($0) }) {
            throw GuardError.blocked("Blocked: signing credential path '\(relPath)' cannot be accessed.")
        }
    }

    static func validateMutableTarget(
        url: URL,
        scope: ScopeKind,
        relPath: String,
        allowSystemRootChildCreation: Bool
    ) throws {
        try validateReadableTarget(url: url, relPath: relPath)

        if isInsideApplicationsBundleRoot(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: mutations inside installed app bundles (Applications/) are prohibited. Use binary_patch_macho or ipa_repack_and_sign instead.")
        }
        if isProtectedFile(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: refusing to modify protected LiveContainer/Studio metadata file '\(relPath)'.")
        }
        if !allowSystemRootChildCreation && isProtectedSystemRoot(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: refusing to overwrite LiveContainer system root '\(relPath)'.")
        }
    }

    static func validateDestructiveSource(
        url: URL,
        scope: ScopeKind,
        relPath: String
    ) throws {
        try validateReadableTarget(url: url, relPath: relPath)

        if relPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw GuardError.blocked("Blocked: refusing to delete, move, or rename scope root ''.")
        }
        if isProtectedSystemRoot(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: refusing to delete, move, or rename LiveContainer system root '\(relPath)'.")
        }
        if isInsideApplicationsBundleRoot(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: mutations inside installed app bundles (Applications/) are prohibited.")
        }
        if isProtectedFile(url: url, scope: scope, relPath: relPath) {
            throw GuardError.blocked("Blocked: refusing to delete, move, or rename protected file '\(relPath)'.")
        }
    }

    static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func canonicalDirPrefix(_ url: URL) -> String {
        let p = canonicalPath(url)
        return p.hasSuffix("/") ? p : p + "/"
    }

    static func isInsideApplicationsBundleRoot(url: URL, scope: ScopeKind, relPath: String) -> Bool {
        if scope == .documents || scope == .appGroup {
            let normalized = relPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            if normalized == "applications" || normalized.hasPrefix("applications/") {
                return true
            }
        }
        let target = canonicalPath(url)
        for root in [LCPath.bundlePath, LCPath.lcGroupBundlePath] {
            let rootPath = canonicalPath(root)
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            if target == rootPath || target.hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    static func isProtectedSystemRoot(url: URL, scope: ScopeKind, relPath: String) -> Bool {
        let normalizedRel = relPath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
        if normalizedRel.isEmpty {
            return true
        }
        if (scope == .documents || scope == .appGroup) && protectedRelativeRoots.contains(normalizedRel) {
            return true
        }

        let target = canonicalPath(url)
        let systemURLs: [URL] = [
            LCPath.docPath,
            LCPath.lcGroupDocPath,
            LCPath.bundlePath,
            LCPath.lcGroupBundlePath,
            LCPath.docPath.appendingPathComponent("Data"),
            LCPath.lcGroupDocPath.appendingPathComponent("Data"),
            LCPath.dataPath,
            LCPath.lcGroupDataPath,
            LCPath.appGroupPath,
            LCPath.lcGroupAppGroupPath,
            LCPath.modulePath,
            LCPath.lcGroupModulePath,
            LCPath.studioProjectsPath,
            LCPath.studioSDKsPath,
            LCPath.agentDataPath,
            LCPath.dumpsPath,
            LCPath.lcGroupDumpsPath,
            FileManager.default.temporaryDirectory
        ]
        for sysURL in systemURLs {
            if target == canonicalPath(sysURL) {
                return true
            }
        }
        return false
    }

    static func isProtectedFile(url: URL, scope: ScopeKind, relPath: String) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if protectedFileNames.contains(name) {
            return true
        }
        if name == "project.json" {
            if scope == .studio {
                return true
            }
            let studioPrefix = canonicalDirPrefix(LCPath.studioProjectsPath)
            if canonicalPath(url).hasPrefix(studioPrefix) {
                return true
            }
        }
        let relLower = relPath.lowercased()
        if relLower.hasSuffix("/project.json") && (scope == .studio || relLower.hasPrefix("studioprojects/")) {
            return true
        }
        return false
    }

    /// Walks a directory or file to verify no signing credential files (and optionally no protected files or symlinks)
    /// are present inside an operation target tree.
    static func ensureTreeContainsNoCredentialsOrProtectedFiles(
        at rootURL: URL,
        scope: ScopeKind,
        checkProtected: Bool
    ) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir) else { return }

        let name = rootURL.lastPathComponent
        if isBlockedCredentialFileName(name) {
            throw GuardError.blocked("Blocked: signing credential file '\(name)' cannot be processed.")
        }
        if checkProtected && isProtectedFile(url: rootURL, scope: scope, relPath: name) {
            throw GuardError.blocked("Blocked: protected metadata file '\(name)' cannot be moved or deleted.")
        }

        guard isDir.boolValue else { return }
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey],
            options: []
        ) else { return }

        var visited = 0
        for case let item as URL in enumerator {
            visited += 1
            if visited > 25_000 { break }
            let itemName = item.lastPathComponent
            if isBlockedCredentialFileName(itemName) {
                throw GuardError.blocked("Blocked: directory contains signing credential file '\(itemName)'.")
            }
            if checkProtected && isProtectedFile(url: item, scope: scope, relPath: itemName) {
                throw GuardError.blocked("Blocked: directory contains protected file '\(itemName)'.")
            }
            if let vals = try? item.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
                if checkProtected {
                    // Reject deleting/moving through escaping symlinks
                    let rootPrefix = canonicalDirPrefix(rootURL)
                    if !canonicalPath(item).hasPrefix(rootPrefix) {
                        throw GuardError.blocked("Blocked: directory contains symlink escaping outside target ('\(itemName)').")
                    }
                }
            }
        }
    }

    static func auditExtractedStagingTree(
        stagingDir: URL,
        destScope: ScopeKind,
        destInStudio: Bool
    ) throws -> (fileCount: Int, totalBytes: Int64) {
        let fm = FileManager.default
        let stagingPrefix = canonicalDirPrefix(stagingDir)
        guard let enumerator = fm.enumerator(
            at: stagingDir,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey],
            options: []
        ) else {
            return (0, 0)
        }

        var fileCount = 0
        var totalBytes: Int64 = 0
        for case let item as URL in enumerator {
            let name = item.lastPathComponent
            let vals = try? item.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            if vals?.isSymbolicLink == true {
                throw GuardError.blocked("Blocked: archive contained symlink entry '\(name)'.")
            }
            if !canonicalPath(item).hasPrefix(stagingPrefix) {
                throw GuardError.blocked("Blocked: archive entry '\(name)' escaped extraction staging root.")
            }
            if isBlockedCredentialFileName(name) {
                throw GuardError.blocked("Blocked: archive contains prohibited signing credential file '\(name)'.")
            }
            if isProtectedFile(url: item, scope: destScope, relPath: name)
                || (destInStudio && name.lowercased() == "project.json") {
                throw GuardError.blocked("Blocked: archive attempts to write protected metadata file '\(name)'.")
            }
            if vals?.isRegularFile == true {
                fileCount += 1
                totalBytes += Int64(vals?.fileSize ?? 0)
            }
        }
        return (fileCount, totalBytes)
    }

    // MARK: - Locked / Hidden App & Container-UUID Guards

    @MainActor
    static func requireUnlockedIfPathInsideAppOrContainer(_ url: URL) async throws {
        // 1. Installed .app bundles guard
        try await LCAgentBinaryPatchTools.requireUnlockedIfPathInsideInstalledApp(url)

        // 2. Installed app data container UUID guard
        let model = DataManager.shared.model
        guard !model.isHiddenAppUnlocked else { return }

        let targetCanonical = canonicalPath(url)
        let dataRoots = [LCPath.dataPath, LCPath.lcGroupDataPath].map { canonicalDirPrefix($0) }
        var containerFolderFromPath: String? = nil
        for prefix in dataRoots where targetCanonical.hasPrefix(prefix) {
            let remainder = String(targetCanonical.dropFirst(prefix.count))
            if let first = remainder.split(separator: "/").first, !first.isEmpty {
                containerFolderFromPath = String(first)
                break
            }
        }

        for app in allUniqueApps(in: model) where (app.uiIsLocked || app.uiIsHidden) {
            if let folder = containerFolderFromPath {
                let matchesUUID = app.uiContainers.contains {
                    $0.folderName.caseInsensitiveCompare(folder) == .orderedSame
                }
                || (app.uiDefaultDataFolder?.caseInsensitiveCompare(folder) == .orderedSame)
                || (app.appInfo.dataUUID?.caseInsensitiveCompare(folder) == .orderedSame)
                if matchesUUID {
                    try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
                    return
                }
            }
            for container in app.uiContainers {
                let cURL = container.resolvedContainerURL ?? container.containerURL
                let cPath = canonicalPath(cURL)
                let cPrefix = cPath.hasSuffix("/") ? cPath : cPath + "/"
                if targetCanonical == cPath || targetCanonical.hasPrefix(cPrefix) {
                    try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
                    return
                }
            }
        }
    }

    @MainActor
    static func collectLockedCanonicalPrefixes() -> [String] {
        let model = DataManager.shared.model
        guard !model.isHiddenAppUnlocked else { return [] }

        var prefixes: [String] = []
        for app in allUniqueApps(in: model) where (app.uiIsLocked || app.uiIsHidden) {
            if let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty {
                prefixes.append(canonicalPath(URL(fileURLWithPath: bundlePath, isDirectory: true)))
            }
            for container in app.uiContainers {
                let cURL = container.resolvedContainerURL ?? container.containerURL
                prefixes.append(canonicalPath(cURL))
                prefixes.append(canonicalPath(LCPath.dataPath.appendingPathComponent(container.folderName, isDirectory: true)))
                prefixes.append(canonicalPath(LCPath.lcGroupDataPath.appendingPathComponent(container.folderName, isDirectory: true)))
            }
            if let defaultFolder = app.uiDefaultDataFolder ?? app.appInfo.dataUUID, isSafeSingleComponent(defaultFolder) {
                prefixes.append(canonicalPath(LCPath.dataPath.appendingPathComponent(defaultFolder, isDirectory: true)))
                prefixes.append(canonicalPath(LCPath.lcGroupDataPath.appendingPathComponent(defaultFolder, isDirectory: true)))
            }
        }
        return prefixes
    }

    static func isPathInsideLockedPrefixes(_ canonicalTarget: String, prefixes: [String]) -> Bool {
        for base in prefixes {
            let withSlash = base.hasSuffix("/") ? base : base + "/"
            if canonicalTarget == base || canonicalTarget.hasPrefix(withSlash) {
                return true
            }
        }
        return false
    }

    // MARK: - Post-Mutation Store Refresh

    @MainActor
    static func notifyPostMutation(scope: ResolvedScope, touchedURLs: [URL]) {
        let modulePrefixes = [LCPath.modulePath, LCPath.lcGroupModulePath].map { canonicalDirPrefix($0) }
        let touchedModules = scope.kind == .modules || touchedURLs.contains { url in
            let p = canonicalPath(url)
            return modulePrefixes.contains(where: { p.hasPrefix($0) || p == String($0.dropLast()) })
        }
        if touchedModules {
            refreshModuleFoldersAndNotify()
        }

        if let studioProjectId = scope.studioProjectId {
            LCStudioProjectStore.touchProjectUpdatedAt(id: studioProjectId)
        } else {
            let studioPrefix = canonicalDirPrefix(LCPath.studioProjectsPath)
            for url in touchedURLs {
                let p = canonicalPath(url)
                if p.hasPrefix(studioPrefix) {
                    let remainder = String(p.dropFirst(studioPrefix.count))
                    if let projectId = remainder.split(separator: "/").first, !projectId.isEmpty {
                        LCStudioProjectStore.touchProjectUpdatedAt(id: String(projectId))
                    }
                }
            }
        }
    }

    @MainActor
    private static func refreshModuleFoldersAndNotify() {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: LCPath.modulePath.path)) ?? []
        var folders: [String] = []
        for rawName in names {
            let lowerRaw = rawName.lowercased()
            guard lowerRaw != "moduleinfo.plist", lowerRaw != "tweakinfo.plist", rawName != ".DS_Store" else { continue }
            let url = LCPath.modulePath.appendingPathComponent(rawName)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let displayName = rawName.hasSuffix(disabledSuffix)
                ? String(rawName.dropLast(disabledSuffix.count))
                : rawName
            let lowerDisplay = displayName.lowercased()
            guard !lowerDisplay.hasSuffix(".framework"),
                  lowerDisplay != "moduleloader.dylib",
                  lowerDisplay != "tweakloader.dylib" else {
                continue
            }
            folders.append(displayName)
        }
        folders.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        let model = DataManager.shared.model
        if model.moduleFolderNames != folders {
            model.moduleFolderNames = folders
        }
        NotificationCenter.default.post(name: LCModuleInstallService.modulesNotificationName, object: nil)
    }

    // MARK: - Installed App Lookup & Formatting Helpers

    @MainActor
    private static func allUniqueApps(in model: SharedModel) -> [LCAppModel] {
        var seen = Set<ObjectIdentifier>()
        var result: [LCAppModel] = []
        for app in model.apps where seen.insert(ObjectIdentifier(app)).inserted {
            result.append(app)
        }
        for app in model.arm32EmuApps where seen.insert(ObjectIdentifier(app)).inserted {
            result.append(app)
        }
        for app in model.hiddenApps where seen.insert(ObjectIdentifier(app)).inserted {
            result.append(app)
        }
        return result
    }

    @MainActor
    private static func findInstalledApp(in model: SharedModel, bundleId: String, name: String) -> LCAppModel? {
        let candidates = allUniqueApps(in: model)
        if !bundleId.isEmpty {
            if let exact = candidates.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame }) {
                return exact
            }
            if let byFolder = candidates.first(where: {
                ($0.appInfo.relativeBundlePath ?? "").caseInsensitiveCompare(bundleId) == .orderedSame
            }) {
                return byFolder
            }
        }
        if !name.isEmpty {
            if let exact = candidates.first(where: { $0.displayName.caseInsensitiveCompare(name) == .orderedSame }) {
                return exact
            }
            if let partial = candidates.first(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                return partial
            }
        }
        return nil
    }

    static func streamingSHA256Hex(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func sniffMagicHeader(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 16), header.count >= 4 else { return nil }
        let bytes = Array(header)
        if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return "ZIP/IPA archive" }
        if bytes.starts(with: [0x62, 0x70, 0x6C, 0x69, 0x73, 0x74]) { return "Binary Property List (bplist)" }
        if bytes.starts(with: [0xCF, 0xFA, 0xED, 0xFE]) || bytes.starts(with: [0xCE, 0xFA, 0xED, 0xFE]) { return "Mach-O binary" }
        if bytes.starts(with: [0xCA, 0xFE, 0xBA, 0xBE]) || bytes.starts(with: [0xBE, 0xBA, 0xFE, 0xCA]) { return "FAT Mach-O binary" }
        if bytes.starts(with: [0x53, 0x51, 0x4C, 0x69, 0x74, 0x65]) { return "SQLite 3 database" }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "PNG image" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "JPEG image" }
        if bytes.starts(with: [0x25, 0x50, 0x44, 0x46]) { return "PDF document" }
        if let str = String(data: header, encoding: .utf8), str.hasPrefix("<?xml") || str.hasPrefix("<plist") {
            return "XML / XML Property List"
        }
        return nil
    }

    static func calculateDirectorySize(at url: URL, maxFiles: Int) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        var count = 0
        for case let item as URL in enumerator {
            count += 1
            if count > maxFiles { break }
            let vals = try? item.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            if vals?.isSymbolicLink != true, vals?.isRegularFile == true {
                total += Int64(vals?.fileSize ?? 0)
            }
        }
        return total
    }

    static func isSafeSingleComponent(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty
            && trimmed == value
            && trimmed != "."
            && trimmed != ".."
            && !trimmed.contains("/")
            && !trimmed.contains("\\")
            && !trimmed.contains("\0")
    }

    static func trimmedArg(_ args: [String: LCJSONValue], _ key: String) -> String {
        (args[key]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func errorOutcome(_ message: String) -> LCAgentToolExecutionOutcome {
        LCAgentToolExecutionOutcome(content: message, isError: true)
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024.0
        if kb < 1024.0 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024.0
        if mb < 1024.0 { return String(format: "%.2f MB", mb) }
        return String(format: "%.2f GB", mb / 1024.0)
    }
}
