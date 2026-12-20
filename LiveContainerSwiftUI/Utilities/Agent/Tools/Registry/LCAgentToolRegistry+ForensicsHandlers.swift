//
//  LCAgentToolRegistry+ForensicsHandlers.swift
//  LiveContainerSwiftUI
//
//  Installed app discovery, debug studio launch, and sandboxed app inspection root resolution.
//

import Foundation

extension LCAgentToolRegistry {
    // MARK: - LiveContainer Apps & Multitask Tool Implementations

    @MainActor
    static func executeListInstalledApps(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let includeHidden = args["include_hidden"]?.boolValue ?? false

        let sourcesVM = AltStoreSourcesViewModel.shared
        await sourcesVM.ensureSourcesLoaded(refreshIfNeeded: false)

        let model = DataManager.shared.model
        var seenVisible = Set<ObjectIdentifier>()
        var visibleApps: [LCAppModel] = []
        for app in model.apps where seenVisible.insert(ObjectIdentifier(app)).inserted {
            visibleApps.append(app)
        }
        for app in model.arm32EmuApps where seenVisible.insert(ObjectIdentifier(app)).inserted {
            visibleApps.append(app)
        }

        var seenHidden = seenVisible
        var hiddenApps: [LCAppModel] = []
        for app in model.hiddenApps where seenHidden.insert(ObjectIdentifier(app)).inserted {
            hiddenApps.append(app)
        }

        let candidateApps = (includeHidden && model.isHiddenAppUnlocked)
            ? (visibleApps + hiddenApps)
            : visibleApps

        let filtered = candidateApps.filter { app in
            guard !query.isEmpty else { return true }
            return app.displayName.localizedCaseInsensitiveContains(query)
                || app.bundleIdentifier.localizedCaseInsensitiveContains(query)
                || (app.appInfo.relativeBundlePath?.localizedCaseInsensitiveContains(query) ?? false)
        }

        let totalInstalled = visibleApps.count + hiddenApps.count
        let configuredSources = sourcesVM.sources.count
        let loadedSources = sourcesVM.sources.filter { $0.source != nil }.count
        let updateCount = sourcesVM.availableUpdates.count
        let refreshNote = (configuredSources > 0 && loadedSources == 0)
            ? " (sources not refreshed yet — call sources_manage refresh/updates)"
            : ""
        let matchPart = query.isEmpty ? "" : " | matching '\(query)': \(filtered.count)"
        let header = "Installed apps: \(totalInstalled) (visible=\(visibleApps.count), hidden=\(hiddenApps.count)) | sources: \(loadedSources)/\(configuredSources) loaded | updates: \(updateCount)\(refreshNote)\(matchPart)"

        let lines = filtered.map { app -> String in
            let runningInMultitask = app.uiContainers.contains {
                MultitaskManager.isUsing(container: $0.folderName)
            }
            let isRunning = app.isAppRunning || runningInMultitask
            let isDebugOpen = (model.activeDebugApp === app)
            let containersDesc = app.uiContainers.map { container -> String in
                let sel = (container.folderName == app.uiSelectedContainer?.folderName) ? "*" : ""
                return "\(container.name)[\(container.folderName)]\(sel)"
            }.joined(separator: ", ")

            var parts: [String] = [
                "- \(app.displayName)",
                "bundleId=\(app.bundleIdentifier)",
                "version=\(app.version)",
                "isRunning=\(isRunning)",
                "debugStudioOpen=\(isDebugOpen)",
                "shared=\(app.uiIsShared)",
                "containers=[\(containersDesc)]"
            ]
            if let candidate = sourcesVM.updateCandidate(for: app) {
                parts.append("update=\(candidate.latestDisplayVersion)")
            }
            if let rawSource = app.appInfo.sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawSource.isEmpty {
                let sourceLabel = URL(string: rawSource)?.host.flatMap { $0.isEmpty ? nil : $0 } ?? rawSource
                parts.append("source=\(sourceLabel)")
            }
            if let modules = (app.uiModuleFolder ?? app.appInfo.moduleFolder)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !modules.isEmpty {
                parts.append("modules=\(modules)")
            }
            if let ignored = app.appInfo.ignoredUpdateVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
               !ignored.isEmpty {
                parts.append("ignoredUpdate=\(ignored)")
            }
            if app.uiIsJITNeeded { parts.append("jit") }
            if app.uiAutoCleanCacheOnLaunch { parts.append("autoClean") }
            if app.uiIsLocked { parts.append("locked") }

            return parts.joined(separator: " | ")
        }

        if lines.isEmpty {
            let emptyLine = query.isEmpty
                ? "No visible installed apps found in LiveContainer."
                : "No installed apps matched query '\(query)'."
            return LCAgentToolExecutionOutcome(content: "\(header)\n\(emptyLine)")
        }
        return LCAgentToolExecutionOutcome(
            content: truncateOutput("\(header)\n" + lines.joined(separator: "\n"))
        )
    }

    static func executeOpenAppDebugStudio(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !bundleId.isEmpty || !name.isEmpty else {
            return LCAgentToolExecutionOutcome(
                content: "Provide either 'bundle_id' or 'name' to open an app in Debug Studio.",
                isError: true
            )
        }

        return await MainActor.run {
            let model = DataManager.shared.model
            guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
                return LCAgentToolExecutionOutcome(
                    content: "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample)",
                    isError: true
                )
            }
            model.activeDebugApp = app
            return LCAgentToolExecutionOutcome(
                content: """
                Opening '\(app.displayName)' (\(app.bundleIdentifier)) in LCDebugStudioView.
                Wait a moment for LCDebugAgent to connect, then call `debug_status` (or `debug_read_logs`, `debug_read_network`, `debug_capture_screenshot`, `debug_view_hierarchy`, `debug_drive_ui` for live runtime inspection).
                Reminder: Static Mach-O reverse-engineering and bundle/container inspection do NOT require Debug Studio — `dump_create_from_app`, `app_list_files`, and `app_read_file` run completely offline even if the app detects debuggers, refuses to attach, or crashes on launch.
                """
            )
        }
    }

    @MainActor
    static func findInstalledApp(
        in model: SharedModel,
        bundleId: String,
        name: String
    ) -> LCAppModel? {
        var seen = Set<ObjectIdentifier>()
        var candidates: [LCAppModel] = []
        for app in model.apps {
            if seen.insert(ObjectIdentifier(app)).inserted {
                candidates.append(app)
            }
        }
        for app in model.arm32EmuApps {
            if seen.insert(ObjectIdentifier(app)).inserted {
                candidates.append(app)
            }
        }
        if model.isHiddenAppUnlocked {
            for app in model.hiddenApps {
                if seen.insert(ObjectIdentifier(app)).inserted {
                    candidates.append(app)
                }
            }
        }

        if !bundleId.isEmpty {
            if let exact = candidates.first(where: { $0.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame }) {
                return exact
            }
            if let pathMatch = candidates.first(where: {
                $0.appInfo.relativeBundlePath?.caseInsensitiveCompare(bundleId) == .orderedSame
            }) {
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
            if let partialBundle = candidates.first(where: {
                $0.bundleIdentifier.localizedCaseInsensitiveContains(bundleId)
            }) {
                return partialBundle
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

    // MARK: - Installed App Forensic File Inspection Tools

    struct ResolvedAppInspectionRoot {
        let displayName: String
        let bundleId: String
        let scope: String
        let scopeLabel: String
        let rootURL: URL
        let stopAccess: () -> Void
    }

    enum AppRootResolution {
        case resolved(ResolvedAppInspectionRoot)
        case failure(LCAgentToolExecutionOutcome)
    }

    static func isHostInspectionScope(_ scope: String) -> Bool {
        scope == "documents" || scope == "app_group" || scope == "host_bundle"
    }

    static func isBlockedCredentialFile(at url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()
        if ext == "p12" || ext == "pfx" {
            return true
        }
        return name == "pass.txt"
            || name.hasPrefix("certpassword")
            || name.hasPrefix("cert_password")
            || name.hasPrefix("certificatepassword")
    }

    @MainActor
    static func resolveAppInspectionRoot(args: [String: LCJSONValue]) async -> AppRootResolution {
        let scope = (args["scope"]?.stringValue ?? "bundle")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        if isHostInspectionScope(scope) {
            let rootURL: URL
            let scopeLabel: String
            switch scope {
            case "documents":
                rootURL = LCPath.docPath
                scopeLabel = "LiveContainer Documents"
            case "app_group":
                rootURL = LCPath.lcGroupDocPath
                scopeLabel = "LiveContainer App Group"
            case "host_bundle":
                rootURL = Bundle.main.bundleURL
                scopeLabel = "LiveContainer.app bundle"
            default:
                return .failure(LCAgentToolExecutionOutcome(content: "Invalid scope '\(scope)'.", isError: true))
            }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(LCAgentToolExecutionOutcome(
                    content: "\(scopeLabel) directory does not exist on disk.",
                    isError: true
                ))
            }
            return .resolved(ResolvedAppInspectionRoot(
                displayName: "LiveContainer",
                bundleId: Bundle.main.bundleIdentifier ?? "host",
                scope: scope,
                scopeLabel: scopeLabel,
                rootURL: rootURL,
                stopAccess: {}
            ))
        }

        guard scope == "bundle" || scope == "data" else {
            return .failure(LCAgentToolExecutionOutcome(
                content: "Invalid scope '\(scope)'. Allowed values: 'bundle', 'data', 'documents', 'app_group', or 'host_bundle'.",
                isError: true
            ))
        }

        let bundleId = args["bundle_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = args["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !bundleId.isEmpty || !name.isEmpty else {
            return .failure(LCAgentToolExecutionOutcome(
                content: "Provide either 'bundle_id' or 'name' to identify the installed LiveContainer app (or use scope 'documents', 'app_group', or 'host_bundle').",
                isError: true
            ))
        }

        let model = DataManager.shared.model
        guard let app = findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            let sample = model.apps.prefix(10).map { "\($0.displayName) (\($0.bundleIdentifier))" }.joined(separator: ", ")
            return .failure(LCAgentToolExecutionOutcome(
                content: "Could not find installed app matching bundle_id='\(bundleId)' name='\(name)'. Available apps: \(sample)",
                isError: true
            ))
        }

        do {
            try await LCAgentLiveContainerTools.requireUnlockedIfNeeded(app)
        } catch {
            return .failure(LCAgentToolExecutionOutcome(
                content: error.localizedDescription,
                isError: true
            ))
        }

        let displayName = app.appInfo.displayName() ?? app.displayName
        let resolvedBundleId = app.bundleIdentifier

        if scope == "bundle" {
            guard let bundlePath = app.appInfo.bundlePath(), !bundlePath.isEmpty else {
                return .failure(LCAgentToolExecutionOutcome(
                    content: "Installed app '\(displayName)' (\(resolvedBundleId)) has no valid .app bundle path on disk.",
                    isError: true
                ))
            }
            let url = URL(fileURLWithPath: bundlePath, isDirectory: true)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
                return .failure(LCAgentToolExecutionOutcome(
                    content: "App bundle directory does not exist on disk for '\(displayName)' (\(resolvedBundleId)).",
                    isError: true
                ))
            }
            return .resolved(ResolvedAppInspectionRoot(
                displayName: displayName,
                bundleId: resolvedBundleId,
                scope: "bundle",
                scopeLabel: ".app bundle",
                rootURL: url,
                stopAccess: {}
            ))
        }

        // scope == "data": resolve the requested or active LiveContainer data container.
        let containerQuery = args["container_folder_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let selectedContainer: LCContainer?
        if !containerQuery.isEmpty {
            let matched = app.uiContainers.first(where: { $0.folderName.caseInsensitiveCompare(containerQuery) == .orderedSame })
                ?? app.uiContainers.first(where: { $0.name.caseInsensitiveCompare(containerQuery) == .orderedSame })
            guard let matched else {
                let available = app.uiContainers.map { "\($0.name)[\($0.folderName)]" }.joined(separator: ", ")
                return .failure(LCAgentToolExecutionOutcome(
                    content: "Data container '\(containerQuery)' not found for '\(displayName)'. Available containers: \(available.isEmpty ? "(none)" : available)",
                    isError: true
                ))
            }
            selectedContainer = matched
        } else {
            selectedContainer = app.uiSelectedContainer ?? app.uiContainers.first
        }

        if let container = selectedContainer {
            let accessed: (url: URL, stopAccess: () -> Void)
            do {
                accessed = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
            } catch {
                return .failure(LCAgentToolExecutionOutcome(
                    content: "Failed to access data container '\(container.name)' [\(container.folderName)] for '\(displayName)': \(error.localizedDescription)",
                    isError: true
                ))
            }
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: accessed.url.path, isDirectory: &isDir)
            guard exists && isDir.boolValue else {
                accessed.stopAccess()
                return .failure(LCAgentToolExecutionOutcome(
                    content: "Data container '\(container.name)' [\(container.folderName)] for '\(displayName)' does not exist on disk yet. Launch the app once first.",
                    isError: true
                ))
            }
            return .resolved(ResolvedAppInspectionRoot(
                displayName: displayName,
                bundleId: resolvedBundleId,
                scope: "data",
                scopeLabel: "data container '\(container.name)' [\(container.folderName)]",
                rootURL: accessed.url,
                stopAccess: accessed.stopAccess
            ))
        }

        if let folderName = (app.uiDefaultDataFolder ?? app.appInfo.dataUUID)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !folderName.isEmpty,
           !folderName.contains("/"),
           !folderName.contains("\\"),
           !folderName.contains("\0"),
           folderName != ".",
           folderName != ".." {
            let primaryBase = app.uiIsShared ? LCPath.lcGroupDataPath : LCPath.dataPath
            let fallbackBase = app.uiIsShared ? LCPath.dataPath : LCPath.lcGroupDataPath
            for base in [primaryBase, fallbackBase] {
                let candidate = base.appendingPathComponent(folderName, isDirectory: true)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                    return .resolved(ResolvedAppInspectionRoot(
                        displayName: displayName,
                        bundleId: resolvedBundleId,
                        scope: "data",
                        scopeLabel: "data container [\(folderName)]",
                        rootURL: candidate,
                        stopAccess: {}
                    ))
                }
            }
        }

        return .failure(LCAgentToolExecutionOutcome(
            content: "Installed app '\(displayName)' (\(resolvedBundleId)) has no active LiveContainer data container on disk yet.",
            isError: true
        ))
    }

    /// Resolves `relativePath` strictly inside `rootURL`, blocking traversal, absolute paths,
    /// backslashes, NUL bytes, and any symlink component escaping or traversing inside the container.
    static func resolveSafeAppContainerPath(
        rootURL: URL,
        relativePath: String,
        allowEmpty: Bool
    ) throws -> URL {
        let fm = FileManager.default
        var rootIsDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &rootIsDir), rootIsDir.boolValue else {
            throw LCStudioProjectStoreError.fileNotFound(relativePath)
        }

        let canonicalRootURL = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let canonicalRootPath = canonicalRootURL.path
        let rootPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"

        var trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if allowEmpty && (trimmed.isEmpty || trimmed == ".") {
            return canonicalRootURL
        }
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }

        if allowEmpty {
            while trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
            if trimmed.isEmpty {
                return canonicalRootURL
            }
        }

        let rawComponents = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !rawComponents.isEmpty else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        for comp in rawComponents {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
        }

        var cursorURL = canonicalRootURL
        for comp in rawComponents {
            cursorURL.appendPathComponent(comp)
            if let values = try? cursorURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
            }
            if fm.fileExists(atPath: cursorURL.path) {
                let resolvedStep = cursorURL.resolvingSymlinksInPath().standardizedFileURL.path
                guard resolvedStep.hasPrefix(rootPrefix) else {
                    throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
                }
            }
        }

        let finalResolved = cursorURL.resolvingSymlinksInPath().standardizedFileURL
        guard finalResolved.path.hasPrefix(rootPrefix) else {
            throw LCStudioProjectStoreError.unsafeRelativePath(relativePath)
        }
        return finalResolved
    }
}
