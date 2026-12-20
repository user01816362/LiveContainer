//
//  LCAgentLiveContainerTools+SourcesAndDownloads.swift
//  LiveContainerSwiftUI
//
//  AltStore/SideStore source catalog and download queue management (`sources_manage`, `downloads_manage`).
//

import Foundation

extension LCAgentLiveContainerTools {
    // MARK: - 16. sources_manage

    @MainActor
    static func executeSourcesManage(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let allowed: Set<String> = [
            "list", "search", "updates", "versions", "install_version",
            "ignore_update", "unignore_update", "refresh", "add", "remove"
        ]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: \(allowed.sorted().joined(separator: ", ")).")
        }

        let vm = AltStoreSourcesViewModel.shared
        let wantRefresh = args["refresh"]?.boolValue ?? false
        if action == "updates" {
            await vm.ensureSourcesLoaded(refreshIfNeeded: true)
        } else if action == "refresh" {
            await vm.ensureSourcesLoaded(refreshIfNeeded: false)
        } else {
            await vm.ensureSourcesLoaded(refreshIfNeeded: wantRefresh)
        }

        switch action {
        case "list":
            if vm.sources.isEmpty {
                return LCAgentToolExecutionOutcome(content: "No AltStore/SideStore sources are configured yet. Use sources_manage(action: 'add', url: '...') to add one.")
            }
            var lines: [String] = ["Configured AltStore/SideStore sources (\(vm.sources.count)):"]
            for item in vm.sources {
                let appCount = item.source?.apps.count ?? 0
                let status: String
                if item.isLoading {
                    status = "loading"
                } else if let err = item.error {
                    status = "error: \(err)"
                } else if item.source != nil {
                    status = "\(appCount) app(s)"
                } else {
                    status = "not loaded (call action='refresh')"
                }
                lines.append("- \(item.displayName) | url=\(item.url.absoluteString) | status=\(status)")
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))

        case "search":
            let query = trimmedArg(args, "query")
            guard !query.isEmpty else {
                return errorOutcome("Missing required parameter 'query' for sources_manage(action: 'search').")
            }
            var hits: [String] = []
            for item in vm.sources {
                guard let source = item.source else { continue }
                for app in source.apps {
                    let matched = app.name.localizedCaseInsensitiveContains(query)
                        || app.bundleIdentifier.localizedCaseInsensitiveContains(query)
                        || (app.developerName?.localizedCaseInsensitiveContains(query) ?? false)
                        || (app.subtitle?.localizedCaseInsensitiveContains(query) ?? false)
                        || (app.description?.localizedCaseInsensitiveContains(query) ?? false)
                    guard matched else { continue }
                    let ver = app.latestVersion?.version ?? "?"
                    let sizeStr = app.latestVersion?.size.map { formatBytes($0) } ?? "?"
                    let dlURL = app.latestVersion?.downloadURL.absoluteString ?? "(no download URL)"
                    let dev = app.developerName.map { " by \($0)" } ?? ""
                    hits.append("- \(app.name)\(dev) | bundleId=\(app.bundleIdentifier) | v\(ver) (\(sizeStr)) | source=\(item.displayName) | downloadURL=\(dlURL)")
                    if hits.count >= 50 { break }
                }
                if hits.count >= 50 { break }
            }
            if hits.isEmpty {
                let unloaded = vm.sources.filter { $0.source == nil }.count
                let hint = unloaded > 0 ? " (\(unloaded) source(s) not yet loaded; try refresh=true or action='refresh')." : "."
                return LCAgentToolExecutionOutcome(
                    content: "No apps matched '\(query)' across \(vm.sources.count) source(s)\(hint)"
                )
            }
            return LCAgentToolExecutionOutcome(
                content: LCAgentToolRegistry.truncateOutput("Source search results for '\(query)' (\(hits.count)):\n" + hits.joined(separator: "\n"))
            )

        case "updates":
            vm.recomputeAvailableUpdates()
            if vm.sources.isEmpty {
                return LCAgentToolExecutionOutcome(content: "No AltStore/SideStore sources are configured.")
            }
            let loadedCount = vm.sources.filter { $0.source != nil }.count
            let loadingCount = vm.sources.filter { $0.isLoading }.count
            let failedSources = vm.sources.filter { $0.error != nil }
            let failedCount = failedSources.count
            let updates = vm.availableUpdates

            if loadedCount == 0 {
                var lines: [String] = [
                    "Unable to check for updates: 0 of \(vm.sources.count) configured source(s) loaded (\(loadingCount) loading, \(failedCount) failed)."
                ]
                for item in failedSources {
                    lines.append("  - \(item.displayName): \(item.error ?? "unknown error")")
                }
                return errorOutcome(lines.joined(separator: "\n"))
            }

            var lines: [String]
            if updates.isEmpty {
                lines = ["All installed apps are up to date across \(loadedCount) loaded source(s) (of \(vm.sources.count) configured)."]
            } else {
                lines = ["Available app updates (\(updates.count)) across \(loadedCount) loaded source(s):"]
                for u in updates {
                    lines.append("- \(u.installedApp.displayName) (\(u.sourceApp.bundleIdentifier)): \(u.currentDisplayVersion) -> \(u.latestDisplayVersion) | source=\(u.sourceName) | downloadURL=\(u.latestVersion.downloadURL.absoluteString)")
                }
            }
            if failedCount > 0 || loadingCount > 0 {
                lines.append("Note: \(failedCount) source(s) failed, \(loadingCount) still loading.")
                for item in failedSources {
                    lines.append("  - \(item.displayName): \(item.error ?? "unknown error")")
                }
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))

        case "versions":
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            let urlArg = trimmedArg(args, "url")
            let model = DataManager.shared.model
            let installedApp = (!bundleId.isEmpty || !name.isEmpty)
                ? LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name)
                : nil
            let groups: [LCAppVersionGroup]
            let targetLabel: String
            if let installedApp {
                groups = vm.versionGroups(for: installedApp)
                targetLabel = "\(installedApp.displayName) (\(installedApp.bundleIdentifier), installed=\(installedApp.appInfo.lcInstalledDisplayVersion))"
            } else if !bundleId.isEmpty {
                groups = vm.versionGroups(
                    forBundleId: bundleId,
                    preferredSourceURL: validateHTTPURL(urlArg),
                    installedApp: nil
                )
                targetLabel = bundleId
            } else {
                return errorOutcome("Provide 'bundle_id' (or an installed app 'name') for sources_manage(action: 'versions').")
            }

            if groups.isEmpty {
                let unloaded = vm.sources.filter { $0.source == nil }.count
                let hint = unloaded > 0 ? " (\(unloaded) source(s) not loaded; try refresh=true)." : "."
                return LCAgentToolExecutionOutcome(content: "No catalog versions found for \(targetLabel)\(hint)")
            }

            var lines: [String] = ["Available versions for \(targetLabel) (\(groups.count)):"]
            if let ignored = installedApp?.appInfo.ignoredUpdateVersion, !ignored.isEmpty {
                lines.append("- ignoredUpdateVersion: \(LCVersionComparator.formatIgnoredUpdateKey(ignored))")
            }
            for group in groups.prefix(60) {
                var flags: [String] = [group.relation.rawValue]
                if group.isBeta { flags.append("beta") }
                if group.isIgnoredUpdate { flags.append("ignored") }
                let sizeStr = group.bestSize.map { formatBytes($0) } ?? "?"
                let dateStr = group.bestReleaseDate.map { formatDate($0) } ?? "?"
                let sourcesList = group.offers.map { $0.sourceName }.joined(separator: ", ")
                lines.append("- \(group.displayVersion) [\(flags.joined(separator: ", "))] | size=\(sizeStr) | date=\(dateStr) | sources=[\(sourcesList)]")
            }
            if groups.count > 60 {
                lines.append("… (\(groups.count - 60) more version(s))")
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))

        case "install_version":
            guard DataManager.shared.model.multiLCStatus != 2 else {
                return errorOutcome("Cannot install app versions from a secondary LiveContainer.")
            }
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            let versionArg = trimmedArg(args, "version")
            let buildArg = trimmedArg(args, "build_version")
            let sourceFilter = trimmedArg(args, "url")
            let shouldIgnoreUpdate = args["ignore_update"]?.boolValue ?? false
            let confirm = args["confirm"]?.boolValue ?? false

            guard !versionArg.isEmpty else {
                return errorOutcome("Missing required parameter 'version' for sources_manage(action: 'install_version').")
            }
            let model = DataManager.shared.model
            let installedApp = (!bundleId.isEmpty || !name.isEmpty)
                ? LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name)
                : nil
            let groups: [LCAppVersionGroup]
            if let installedApp {
                groups = vm.versionGroups(for: installedApp)
            } else if !bundleId.isEmpty {
                groups = vm.versionGroups(forBundleId: bundleId, preferredSourceURL: validateHTTPURL(sourceFilter), installedApp: nil)
            } else {
                return errorOutcome("Provide 'bundle_id' (or an installed app 'name') for sources_manage(action: 'install_version').")
            }

            let normalizedTargetVer = LCVersionComparator.normalizeVersion(versionArg)
            let normalizedTargetBuild = LCVersionComparator.normalizeBuild(buildArg.isEmpty ? nil : buildArg)
            guard let matchedGroup = groups.first(where: { group in
                let verMatch = group.version.caseInsensitiveCompare(versionArg) == .orderedSame
                    || LCVersionComparator.normalizeVersion(group.version).caseInsensitiveCompare(normalizedTargetVer) == .orderedSame
                guard verMatch else { return false }
                if let normalizedTargetBuild {
                    let gBuild = LCVersionComparator.normalizeBuild(group.buildVersion)
                    return gBuild?.caseInsensitiveCompare(normalizedTargetBuild) == .orderedSame
                }
                return true
            }) else {
                let sample = groups.prefix(10).map(\.displayVersion).joined(separator: ", ")
                return errorOutcome("Version '\(versionArg)'\(buildArg.isEmpty ? "" : " (\(buildArg))") was not found. Available: \(sample.isEmpty ? "(none)" : sample)")
            }

            let offer: LCSourceVersionOffer
            if !sourceFilter.isEmpty {
                let normalizedSource = vm.normalizeSourceURL(from: sourceFilter)
                guard let matchedOffer = matchedGroup.offers.first(where: { o in
                    (normalizedSource != nil && o.sourceURL.absoluteString.caseInsensitiveCompare(normalizedSource!.absoluteString) == .orderedSame)
                        || o.sourceURL.absoluteString.caseInsensitiveCompare(sourceFilter) == .orderedSame
                        || o.sourceName.caseInsensitiveCompare(sourceFilter) == .orderedSame
                }) else {
                    let availSources = matchedGroup.offers.map { "\($0.sourceName) (\($0.sourceURL.absoluteString))" }.joined(separator: ", ")
                    return errorOutcome("Version \(matchedGroup.displayVersion) is not offered by source '\(sourceFilter)'. Available sources: \(availSources)")
                }
                offer = matchedOffer
            } else {
                offer = matchedGroup.primaryOffer
            }

            if matchedGroup.relation == .downgrade && !confirm {
                let currentVer = installedApp?.appInfo.lcInstalledDisplayVersion ?? "installed"
                return errorOutcome("Safety guard: installing \(offer.displayVersion) is a downgrade from \(currentVer). Confirm with ask_user first and pass confirm=true.")
            }

            let ignoreKey: String? = shouldIgnoreUpdate
                ? groups.first(where: { $0.relation == .update })?.updateKey
                : nil
            vm.enqueueVersionInstall(offer, targetApp: installedApp, ignoreUpdateKeyAfterInstall: ignoreKey)
            let ignoreNote = ignoreKey.map { " (will ignore updates up to \(LCVersionComparator.formatIgnoredUpdateKey($0)) after install)" } ?? ""
            return LCAgentToolExecutionOutcome(
                content: "Enqueued \(matchedGroup.relation.rawValue) for '\(installedApp?.displayName ?? offer.sourceAppName)' (\(offer.bundleIdentifier)) -> \(offer.displayVersion) from '\(offer.sourceName)'\(ignoreNote)."
            )

        case "ignore_update":
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            guard !bundleId.isEmpty || !name.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'name' for sources_manage(action: 'ignore_update').")
            }
            let model = DataManager.shared.model
            guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
            }
            vm.recomputeAvailableUpdates()
            if let candidate = vm.updateCandidate(for: app) {
                vm.ignoreUpdate(candidate)
                return LCAgentToolExecutionOutcome(
                    content: "Ignored updates for '\(app.displayName)' up to \(candidate.latestDisplayVersion)."
                )
            }
            let versionArg = trimmedArg(args, "version")
            if !versionArg.isEmpty {
                let buildArg = trimmedArg(args, "build_version")
                let key = LCVersionComparator.updateKey(version: versionArg, build: buildArg.isEmpty ? nil : buildArg)
                app.appInfo.ignoredUpdateVersion = key
                app.appInfo.save()
                vm.recomputeAvailableUpdates()
                return LCAgentToolExecutionOutcome(
                    content: "Ignored updates for '\(app.displayName)' up to \(LCVersionComparator.formatIgnoredUpdateKey(key))."
                )
            }
            return errorOutcome("No active update candidate found for '\(app.displayName)'. Pass refresh=true or specify an explicit 'version'.")

        case "unignore_update":
            let bundleId = trimmedArg(args, "bundle_id")
            let name = trimmedArg(args, "name")
            guard !bundleId.isEmpty || !name.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'name' for sources_manage(action: 'unignore_update').")
            }
            let model = DataManager.shared.model
            guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
                return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
            }
            guard let prev = app.appInfo.ignoredUpdateVersion, !prev.isEmpty else {
                return LCAgentToolExecutionOutcome(content: "'\(app.displayName)' does not currently have an ignored update version.")
            }
            vm.unignoreUpdate(for: app)
            return LCAgentToolExecutionOutcome(
                content: "Cleared ignored update version for '\(app.displayName)' (was: \(LCVersionComparator.formatIgnoredUpdateKey(prev)))."
            )

        case "refresh":
            let rawURL = trimmedArg(args, "url")
            if !rawURL.isEmpty {
                progressHandler?("Refreshing source…", rawURL)
                let found = await vm.refreshSource(url: rawURL)
                guard found else {
                    return errorOutcome("No configured source matched '\(rawURL)'. Call sources_manage(action: 'list') to see configured sources.")
                }
                let normalized = vm.normalizeSourceURL(from: rawURL)
                let item = vm.sources.first(where: { s in
                    (normalized != nil && s.url.absoluteString.caseInsensitiveCompare(normalized!.absoluteString) == .orderedSame)
                        || s.url.absoluteString.caseInsensitiveCompare(rawURL) == .orderedSame
                        || s.displayName.caseInsensitiveCompare(rawURL) == .orderedSame
                })
                if let item {
                    let status = item.error.map { "error: \($0)" } ?? "\(item.source?.apps.count ?? 0) app(s)"
                    return LCAgentToolExecutionOutcome(
                        content: "Refreshed source '\(item.displayName)' (\(item.url.absoluteString)) — \(status); \(vm.availableUpdates.count) update(s) available.",
                        isError: item.error != nil
                    )
                }
                return LCAgentToolExecutionOutcome(content: "Refreshed source '\(rawURL)'; \(vm.availableUpdates.count) update(s) available.")
            }

            progressHandler?("Refreshing sources…", "\(vm.sources.count) source(s)")
            await vm.refreshAllSources()
            let loadedCount = vm.sources.filter { $0.source != nil }.count
            let failedSources = vm.sources.filter { $0.error != nil }
            var msg = "Refreshed \(vm.sources.count) source(s): \(loadedCount) loaded, \(failedSources.count) failed, \(vm.availableUpdates.count) update(s) available."
            for item in failedSources {
                msg += "\n  - \(item.displayName): \(item.error ?? "unknown error")"
            }
            return LCAgentToolExecutionOutcome(content: msg)

        case "add":
            let rawURL = trimmedArg(args, "url")
            guard !rawURL.isEmpty else {
                return errorOutcome("Missing required parameter 'url' for sources_manage(action: 'add').")
            }
            guard !rawURL.hasPrefix("/"), let validatedURL = validateHTTPURL(rawURL) else {
                return errorOutcome("Invalid source URL '\(rawURL)'. Only http:// and https:// URLs with a valid host are allowed (file:// and local paths are rejected).")
            }
            progressHandler?("Adding source…", validatedURL.absoluteString)
            if let errorMessage = await vm.addSource(from: validatedURL.absoluteString) {
                return errorOutcome("Failed to add source '\(validatedURL.absoluteString)': \(errorMessage)")
            }
            let normalizedURL = vm.normalizeSourceURL(from: validatedURL.absoluteString) ?? validatedURL
            if let added = vm.sources.first(where: { $0.url.absoluteString.caseInsensitiveCompare(normalizedURL.absoluteString) == .orderedSame }) {
                let appCount = added.source?.apps.count ?? 0
                let errSuffix = added.error.map { " (fetch warning: \($0))" } ?? ""
                return LCAgentToolExecutionOutcome(
                    content: "Added source '\(added.displayName)' (\(added.url.absoluteString)) — \(appCount) app(s)\(errSuffix)."
                )
            }
            return LCAgentToolExecutionOutcome(content: "Added source '\(normalizedURL.absoluteString)'.")

        case "remove":
            guard args["confirm"]?.boolValue == true else {
                return errorOutcome("Safety guard: sources_manage(action: 'remove') removes a configured source and its cache. Confirm with ask_user first and pass confirm=true.")
            }
            let rawURL = trimmedArg(args, "url")
            guard !rawURL.isEmpty else {
                return errorOutcome("Missing required parameter 'url' for sources_manage(action: 'remove').")
            }
            let normalized = vm.normalizeSourceURL(from: rawURL)
            let target: AltStoreSourcesViewModel.SourceItem?
            let exactURLMatches = vm.sources.filter { item in
                item.url.absoluteString.caseInsensitiveCompare(rawURL) == .orderedSame
                    || (normalized != nil && item.url.absoluteString.caseInsensitiveCompare(normalized!.absoluteString) == .orderedSame)
            }
            if exactURLMatches.count == 1 {
                target = exactURLMatches[0]
            } else {
                let exactNameMatches = vm.sources.filter {
                    $0.displayName.caseInsensitiveCompare(rawURL) == .orderedSame
                }
                if exactNameMatches.count == 1 {
                    target = exactNameMatches[0]
                } else if exactNameMatches.count > 1 {
                    let list = exactNameMatches.map { "\($0.displayName) (\($0.url.absoluteString))" }.joined(separator: ", ")
                    return errorOutcome("Ambiguous source name '\(rawURL)' matched \(exactNameMatches.count) sources: \(list). Pass the exact source URL.")
                } else {
                    guard rawURL.count >= 3 else {
                        return errorOutcome("Source query '\(rawURL)' is too short/broad. Pass the exact source URL or name.")
                    }
                    let substringMatches = vm.sources.filter {
                        $0.url.absoluteString.localizedCaseInsensitiveContains(rawURL)
                            || $0.displayName.localizedCaseInsensitiveContains(rawURL)
                    }
                    if substringMatches.count == 1 {
                        target = substringMatches[0]
                    } else if substringMatches.count > 1 {
                        let list = substringMatches.map { "\($0.displayName) (\($0.url.absoluteString))" }.joined(separator: ", ")
                        return errorOutcome("Ambiguous source query '\(rawURL)' matched \(substringMatches.count) sources: \(list). Pass the exact source URL.")
                    } else {
                        target = nil
                    }
                }
            }

            guard let target else {
                return errorOutcome("No configured source matched '\(rawURL)'. Call sources_manage(action: 'list') to see configured sources.")
            }
            let removedName = target.displayName
            let removedURL = target.url.absoluteString
            await vm.removeSourceAndWait(target)
            return LCAgentToolExecutionOutcome(content: "Removed source '\(removedName)' (\(removedURL)).")

        default:
            return errorOutcome("Unsupported sources action '\(action)'.")
        }
    }

    // MARK: - 17. downloads_manage

    @MainActor
    static func executeDownloadsManage(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let allowed: Set<String> = [
            "list", "download_ipa", "download_module", "update_app", "update_all",
            "pause", "resume", "cancel", "retry", "clear_completed"
        ]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: \(allowed.sorted().joined(separator: ", ")).")
        }

        let dm = LCDownloadManager.shared

        switch action {
        case "list":
            if dm.items.isEmpty {
                return LCAgentToolExecutionOutcome(content: "Download queue is empty.")
            }
            var lines: [String] = ["Download queue (\(dm.items.count) item(s), active=\(dm.activeCount)):"]
            for item in dm.items {
                let kindLabel: String
                switch item.kind {
                case .ipa(_, let ver, _, let targetId, _):
                    let verPart = ver.map { " v\($0)" } ?? ""
                    let targetPart = targetId.map { " target=\($0)" } ?? ""
                    kindLabel = "IPA\(verPart)\(targetPart)"
                case .module(let destPath):
                    kindLabel = "Module -> \(URL(fileURLWithPath: destPath).lastPathComponent)"
                }
                let pct = Int((min(max(item.progress, 0), 1) * 100).rounded())
                lines.append("- id=\(item.id.uuidString) | \(item.displayName) | \(kindLabel) | \(pct)% | state=\(downloadStateName(item.state)) (\(item.statusText)) | url=\(item.url.absoluteString)")
            }
            return LCAgentToolExecutionOutcome(content: LCAgentToolRegistry.truncateOutput(lines.joined(separator: "\n")))

        case "download_ipa":
            guard DataManager.shared.model.multiLCStatus != 2 else {
                return errorOutcome("Cannot download/install IPAs from a secondary LiveContainer.")
            }
            let rawURL = trimmedArg(args, "url")
            if rawURL.lowercased().hasPrefix("itms-services://") {
                return errorOutcome("itms-services:// manifest URLs are not supported directly by LCDownloadManager; resolve the direct http:// or https:// IPA URL first (or install from LiveContainer's App List URL prompt).")
            }
            guard let url = validateHTTPURL(rawURL) else {
                return errorOutcome("Provide a valid http:// or https:// 'url' for download_ipa.")
            }
            guard !LCStoreCatalog.isStorePage(url) else {
                return errorOutcome("Open Apple product and invitation pages through Discover. A file download needs a direct URL.")
            }
            let displayName = trimmedArg(args, "display_name")
            let bundleId = trimmedArg(args, "bundle_id")
            let rawSourceURL = trimmedArg(args, "source_url")
            var validatedSourceURL: String? = nil
            if !rawSourceURL.isEmpty {
                guard let parsedSource = validateHTTPURL(rawSourceURL) else {
                    return errorOutcome("Invalid 'source_url' '\(rawSourceURL)'. Expected an http:// or https:// URL.")
                }
                validatedSourceURL = parsedSource.absoluteString
            }
            let versionArg = trimmedArg(args, "version")
            let buildVersionArg = trimmedArg(args, "build_version")

            var targetBundleId: String? = bundleId.isEmpty ? nil : bundleId
            var targetRelPath: String? = nil
            if !bundleId.isEmpty,
               let existing = LCAgentToolRegistry.findInstalledApp(in: DataManager.shared.model, bundleId: bundleId, name: "") {
                targetBundleId = existing.bundleIdentifier
                targetRelPath = existing.appInfo.relativeBundlePath
            }

            let resolvedName = displayName.isEmpty ? url.deletingPathExtension().lastPathComponent : displayName
            let item = dm.enqueueAppDownload(
                url: url,
                displayName: resolvedName,
                sourceURL: validatedSourceURL,
                version: versionArg.isEmpty ? nil : versionArg,
                buildVersion: buildVersionArg.isEmpty ? nil : buildVersionArg,
                targetAppBundleId: targetBundleId,
                targetRelativePath: targetRelPath
            )
            return LCAgentToolExecutionOutcome(
                content: "Enqueued IPA download '\(item.displayName)' (task_id=\(item.id.uuidString), url=\(url.absoluteString))."
            )

        case "download_module":
            let rawURL = trimmedArg(args, "url")
            guard let url = validateHTTPURL(rawURL) else {
                return errorOutcome("Provide a valid http:// or https:// 'url' for download_module.")
            }
            let displayName = trimmedArg(args, "display_name")
            let moduleFolder = trimmedArg(args, "module_folder")
            let destFolder: URL
            if moduleFolder.isEmpty {
                destFolder = LCPath.modulePath
            } else {
                guard isSafeSingleComponent(moduleFolder) else {
                    return errorOutcome("Invalid module_folder '\(moduleFolder)'.")
                }
                destFolder = LCPath.modulePath.appendingPathComponent(moduleFolder, isDirectory: true)
                try? FileManager.default.createDirectory(at: destFolder, withIntermediateDirectories: true)
            }
            let item = dm.enqueueModuleDownload(
                url: url,
                displayName: displayName.isEmpty ? nil : displayName,
                destinationFolder: destFolder
            )
            return LCAgentToolExecutionOutcome(
                content: "Enqueued module download '\(item.displayName)' -> '\(destFolder.lastPathComponent)/' (task_id=\(item.id.uuidString))."
            )

        case "update_app":
            guard DataManager.shared.model.multiLCStatus != 2 else {
                return errorOutcome("Cannot update apps from a secondary LiveContainer.")
            }
            let bundleId = trimmedArg(args, "bundle_id")
            let displayName = trimmedArg(args, "display_name")
            guard !bundleId.isEmpty || !displayName.isEmpty else {
                return errorOutcome("Provide 'bundle_id' or 'display_name' for update_app.")
            }
            let vm = AltStoreSourcesViewModel.shared
            await vm.ensureSourcesLoaded(refreshIfNeeded: true)
            vm.recomputeAvailableUpdates()

            guard let candidate = vm.availableUpdates.first(where: { u in
                (!bundleId.isEmpty && (u.sourceApp.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame
                                       || u.installedApp.bundleIdentifier.caseInsensitiveCompare(bundleId) == .orderedSame))
                    || (!displayName.isEmpty && u.installedApp.displayName.localizedCaseInsensitiveContains(displayName))
            }) else {
                let failedNote = (vm.sources.allSatisfy { $0.source == nil } && !vm.sources.isEmpty)
                    ? " (0 of \(vm.sources.count) source(s) loaded; check sources_manage(action: 'list'))."
                    : ". Call sources_manage(action: 'refresh') or sources_manage(action: 'updates')."
                return errorOutcome("No available source update found matching bundle_id='\(bundleId)' display_name='\(displayName)'\(failedNote)")
            }
            vm.enqueueUpdate(candidate)
            return LCAgentToolExecutionOutcome(
                content: "Enqueued update for '\(candidate.installedApp.displayName)' (\(candidate.sourceApp.bundleIdentifier)): \(candidate.currentDisplayVersion) -> \(candidate.latestDisplayVersion) from '\(candidate.sourceName)'."
            )

        case "update_all":
            guard DataManager.shared.model.multiLCStatus != 2 else {
                return errorOutcome("Cannot update apps from a secondary LiveContainer.")
            }
            let vm = AltStoreSourcesViewModel.shared
            await vm.ensureSourcesLoaded(refreshIfNeeded: true)
            vm.recomputeAvailableUpdates()
            if !vm.sources.isEmpty && vm.sources.allSatisfy({ $0.source == nil }) {
                let failedCount = vm.sources.filter { $0.error != nil }.count
                return errorOutcome("Unable to check for updates: 0 of \(vm.sources.count) source(s) loaded (\(failedCount) failed).")
            }
            let count = vm.availableUpdates.count
            guard count > 0 else {
                return LCAgentToolExecutionOutcome(content: "No app updates are currently available to enqueue.")
            }
            let names = vm.availableUpdates.map { "\($0.installedApp.displayName) (\($0.latestDisplayVersion))" }
            vm.enqueueUpdateAll()
            return LCAgentToolExecutionOutcome(
                content: "Enqueued \(count) app update(s): \(names.joined(separator: ", "))."
            )

        case "pause", "resume", "cancel", "retry":
            let taskIdArg = trimmedArg(args, "task_id")
            let displayNameArg = trimmedArg(args, "display_name")
            guard !taskIdArg.isEmpty || !displayNameArg.isEmpty else {
                return errorOutcome("Provide 'task_id' (or 'display_name') for download action '\(action)'.")
            }
            guard let item = dm.items.first(where: { item in
                if !taskIdArg.isEmpty && item.id.uuidString.lowercased().hasPrefix(taskIdArg.lowercased()) {
                    return true
                }
                if !displayNameArg.isEmpty && item.displayName.localizedCaseInsensitiveContains(displayNameArg) {
                    return true
                }
                return false
            }) else {
                return errorOutcome("No download task matched task_id='\(taskIdArg)' display_name='\(displayNameArg)'. Call downloads_manage(action: 'list').")
            }

            switch action {
            case "pause":
                dm.pause(item)
                return LCAgentToolExecutionOutcome(content: "Paused download '\(item.displayName)' (\(item.id.uuidString)).")
            case "resume":
                dm.resume(item)
                return LCAgentToolExecutionOutcome(content: "Resumed download '\(item.displayName)' (\(item.id.uuidString)).")
            case "cancel":
                if case .installing = item.state {
                    return errorOutcome("Cannot cancel '\(item.displayName)' while installation is actively writing to disk.")
                }
                dm.cancel(item)
                return LCAgentToolExecutionOutcome(content: "Cancelled download '\(item.displayName)' (\(item.id.uuidString)).")
            case "retry":
                dm.retry(item)
                return LCAgentToolExecutionOutcome(content: "Retrying download '\(item.displayName)' (\(item.id.uuidString)).")
            default:
                return errorOutcome("Unsupported action '\(action)'.")
            }

        case "clear_completed":
            let before = dm.items.count
            dm.clearCompleted()
            let removed = max(0, before - dm.items.count)
            return LCAgentToolExecutionOutcome(content: "Cleared \(removed) finished download item(s) from the queue.")

        default:
            return errorOutcome("Unsupported downloads action '\(action)'.")
        }
    }

    private static func downloadStateName(_ state: LCDownloadTaskItem.State) -> String {
        switch state {
        case .queued: return "queued"
        case .downloading: return "downloading"
        case .paused: return "paused"
        case .installing(let phase): return "installing(\(phase))"
        case .completed: return "completed"
        case .failed(let message): return "failed(\(message))"
        }
    }

    private static func validateHTTPURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            return nil
        }
        return url
    }
}
