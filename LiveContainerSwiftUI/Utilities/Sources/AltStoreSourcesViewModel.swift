//
//  AltStoreSourcesViewModel.swift
//  LiveContainerSwiftUI
//
//  AltStore sources state management, update detection, and disk cache persistence.
//

import Combine
import CryptoKit
import Foundation

@MainActor
final class AltStoreSourcesViewModel: ObservableObject {
    static let shared = AltStoreSourcesViewModel()

    struct SourceItem: Identifiable, Hashable {
        let id: URL
        let url: URL
        var source: AltStoreSource?
        var isLoading: Bool
        var error: String?

        init(url: URL, isLoading: Bool = false, source: AltStoreSource? = nil, error: String? = nil) {
            self.url = url
            self.id = url
            self.isLoading = isLoading
            self.source = source
            self.error = error
        }

        var displayName: String {
            if let source {
                return source.name
            }
            if let host = url.host, !host.isEmpty {
                return host
            }
            return url.absoluteString
        }

        var primaryIconURL: URL? {
            if let icon = source?.iconURL {
                return icon
            }
            if let appIcon = source?.apps.first(where: { $0.iconURL != nil })?.iconURL {
                return appIcon
            }
            return nil
        }
    }

    @Published private(set) var sources: [SourceItem] = []
    @Published private(set) var availableUpdates: [LCAppUpdateCandidate] = []
    @Published var isRefreshingAll = false
    private let defaultsKey = "LCAltStoreSourceURLs"
    private(set) var hasLoadedSources = false
    private var initialCacheLoadTask: Task<Void, Never>?
    private var activeRefreshTask: Task<Void, Never>?
    private var indexRebuildTask: Task<Void, Never>?
    private var indexRebuildTaskGeneration = 0
    private var isCatalogIndexBuilt = false
    private var updateCandidatesByAppId: [String: LCAppUpdateCandidate] = [:]
    private var updateCandidatesBySourceAndBundle: [String: LCAppUpdateCandidate] = [:]
    private var installedAppsByBundleId: [String: LCAppModel] = [:]
    private var catalogIndex = AltStoreCatalogIndex.empty
    private var indexGeneration = 0

    private nonisolated static let autoRefreshTTL: TimeInterval = 30 * 60

    private var isCatalogIndexEmpty: Bool {
        catalogIndex.offersByBundleId.isEmpty && catalogIndex.sourceAppsByBundleId.isEmpty
    }

    func loadSourcesIfNeeded() {
        loadSourcesFromCache(triggerBackgroundRefresh: true)
    }

    func ensureSourcesLoaded(refreshIfNeeded: Bool = false) async {
        if !hasLoadedSources {
            loadSourcesFromCache(triggerBackgroundRefresh: false)
        }
        if let cacheTask = initialCacheLoadTask {
            await cacheTask.value
        }
        if let rebuildTask = indexRebuildTask {
            await rebuildTask.value
        }
        guard refreshIfNeeded else { return }
        if let existingRefresh = activeRefreshTask {
            await existingRefresh.value
        } else if sources.contains(where: { $0.source == nil }) || !isCatalogIndexBuilt {
            await refreshAllSources(force: true)
        }
        if let rebuildTask = indexRebuildTask {
            await rebuildTask.value
        }
    }

    private func loadSourcesFromCache(triggerBackgroundRefresh: Bool) {
        guard !hasLoadedSources else { return }
        hasLoadedSources = true

        let defaults = UserDefaults.standard
        let stored = defaults.array(forKey: defaultsKey) as? [String] ?? []
        let urls = stored.compactMap { URL(string: $0) }
        guard !urls.isEmpty else {
            isCatalogIndexBuilt = true
            return
        }

        // Populate placeholders immediately on MainActor with zero blocking I/O
        self.sources = urls.map { SourceItem(url: $0, isLoading: false) }
        let initialGeneration = indexGeneration
        let expectedURLSet = Set(urls)

        // Decode cached repositories and build the version catalog index off-thread
        initialCacheLoadTask = Task { @MainActor [weak self] in
            defer { self?.initialCacheLoadTask = nil }

            let (loaded, builtIndex) = await Task.detached(priority: .utility) { () -> ([URL: AltStoreSource], AltStoreCatalogIndex) in
                var loaded: [URL: AltStoreSource] = [:]
                var snapshots: [AltStoreCatalogSourceSnapshot] = []
                for url in urls {
                    if let data = Self.cachedData(for: url),
                       let cachedSource = try? AltStoreSourceLoader.decode(from: data, baseURL: url) {
                        loaded[url] = cachedSource
                        snapshots.append(AltStoreCatalogSourceSnapshot(
                            url: url,
                            displayName: cachedSource.name,
                            iconURL: cachedSource.iconURL ?? cachedSource.apps.first(where: { $0.iconURL != nil })?.iconURL,
                            source: cachedSource
                        ))
                    }
                }
                let builtIndex = AltStoreCatalogIndex.build(from: snapshots)
                return (loaded, builtIndex)
            }.value

            guard let self else { return }
            var updated = self.sources
            var hasAnyChanges = false
            for i in updated.indices {
                if updated[i].source == nil, let source = loaded[updated[i].url] {
                    updated[i].source = source
                    hasAnyChanges = true
                }
            }
            if hasAnyChanges {
                self.sources = updated
                if self.indexGeneration == initialGeneration && Set(updated.map(\.url)) == expectedURLSet {
                    self.indexGeneration += 1
                    self.catalogIndex = builtIndex
                    self.isCatalogIndexBuilt = true
                    self.recomputeAvailableUpdates()
                } else {
                    self.scheduleIndexRebuild()
                }
            }

            if triggerBackgroundRefresh {
                Task { [weak self] in
                    await self?.refreshAllSources(force: false)
                }
            }
        }
    }

    func addSource(from rawValue: String) async -> String? {
        guard let normalizedURL = normalizeSourceURL(from: rawValue) else {
            return "lc.sources.error.invalidUrl".loc
        }

        if sources.contains(where: { $0.url == normalizedURL }) {
            return "lc.sources.error.duplicate".loc
        }

        sources.append(SourceItem(url: normalizedURL, isLoading: true))
        persistSources()
        await refreshSource(url: normalizedURL)
        await rebuildCatalogIndexAndUpdates()
        return nil
    }

    /// Edits a source URL in place: removes the old entry and its cache, then
    /// adds and refreshes the replacement. Rejects invalid or duplicate URLs.
    func replaceSource(_ item: SourceItem, with rawValue: String) async -> String? {
        guard let normalizedURL = normalizeSourceURL(from: rawValue) else {
            return "lc.sources.error.invalidUrl".loc
        }
        if normalizedURL == item.url { return nil }
        if sources.contains(where: { $0.url == normalizedURL && $0.id != item.id }) {
            return "lc.sources.error.duplicate".loc
        }

        let oldURL = item.url
        sources.removeAll { $0.id == item.id }
        Task.detached(priority: .background) { Self.removeCache(for: oldURL) }
        sources.append(SourceItem(url: normalizedURL, isLoading: true))
        persistSources()
        await refreshSource(url: normalizedURL)
        await rebuildCatalogIndexAndUpdates()
        return nil
    }

    func removeSource(_ item: SourceItem) {
        sources.removeAll { $0.id == item.id }
        persistSources()
        let urlToRemove = item.url
        Task.detached(priority: .background) {
            Self.removeCache(for: urlToRemove)
        }
        scheduleIndexRebuild()
    }

    func removeSourceAndWait(_ item: SourceItem) async {
        removeSource(item)
        if let task = indexRebuildTask {
            await task.value
        }
    }

    func refreshSource(_ item: SourceItem) async {
        await refreshSource(url: item.url)
        await rebuildCatalogIndexAndUpdates()
    }

    @discardableResult
    func refreshSource(url rawURL: String) async -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let normalized = normalizeSourceURL(from: trimmed)
        let matched = sources.first(where: { item in
            if let normalized {
                return item.url.absoluteString.caseInsensitiveCompare(normalized.absoluteString) == .orderedSame
            }
            return false
        }) ?? sources.first(where: {
            $0.url.absoluteString.caseInsensitiveCompare(trimmed) == .orderedSame
        }) ?? sources.first(where: {
            $0.displayName.caseInsensitiveCompare(trimmed) == .orderedSame
        })
        guard let matched else {
            return false
        }
        await refreshSource(matched)
        return true
    }

    func refreshAllSources(force: Bool = true) async {
        if let existing = activeRefreshTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.activeRefreshTask = nil }
            await self.performRefreshAllSources(force: force)
        }
        activeRefreshTask = task
        await task.value
    }

    private func performRefreshAllSources(force: Bool) async {
        guard !sources.isEmpty else {
            await rebuildCatalogIndexAndUpdates()
            return
        }

        let now = Date()
        let urlsToFetch: [URL]
        if force {
            urlsToFetch = sources.map(\.url)
        } else {
            urlsToFetch = sources.compactMap { item -> URL? in
                guard item.source != nil else { return item.url }
                if let meta = Self.cachedMetadata(for: item.url),
                   now.timeIntervalSince(meta.lastRefreshedAt) < Self.autoRefreshTTL {
                    return nil
                }
                return item.url
            }
        }

        guard !urlsToFetch.isEmpty else {
            if !isCatalogIndexBuilt {
                await rebuildCatalogIndexAndUpdates()
            } else {
                recomputeAvailableUpdates()
            }
            return
        }

        isRefreshingAll = true
        defer { isRefreshingAll = false }

        let fetchSet = Set(urlsToFetch)
        var initialSources = sources
        for index in initialSources.indices where fetchSet.contains(initialSources[index].url) {
            initialSources[index].isLoading = true
            initialSources[index].error = nil
        }
        sources = initialSources

        enum SourceRefreshOutcome: Sendable {
            case updated(AltStoreSource, changed: Bool)
            case notModified
        }

        let results: [URL: Result<SourceRefreshOutcome, Error>] = await withTaskGroup(of: (URL, Result<SourceRefreshOutcome, Error>).self) { group in
            for url in urlsToFetch {
                group.addTask {
                    do {
                        let prevData = Self.cachedData(for: url)
                        let prevMeta = Self.cachedMetadata(for: url)
                        let fetchResult = try await AltStoreSourceLoader.loadConditional(
                            from: url,
                            etag: prevMeta?.etag,
                            lastModified: prevMeta?.lastModified,
                            hasCachedData: prevData != nil
                        )
                        switch fetchResult {
                        case let .notModified(etag, lastModified):
                            Self.storeMetadata(
                                AltStoreSourceCacheMetadata(
                                    lastRefreshedAt: Date(),
                                    etag: etag ?? prevMeta?.etag,
                                    lastModified: lastModified ?? prevMeta?.lastModified
                                ),
                                for: url
                            )
                            return (url, .success(.notModified))
                        case let .updated(source, data, etag, lastModified):
                            let changed = (prevData != data)
                            if changed {
                                Self.storeCache(data, for: url)
                            }
                            Self.storeMetadata(
                                AltStoreSourceCacheMetadata(
                                    lastRefreshedAt: Date(),
                                    etag: etag,
                                    lastModified: lastModified
                                ),
                                for: url
                            )
                            return (url, .success(.updated(source, changed: changed)))
                        }
                    } catch {
                        return (url, .failure(error))
                    }
                }
            }

            var collected: [URL: Result<SourceRefreshOutcome, Error>] = [:]
            for await (url, result) in group {
                collected[url] = result
            }
            return collected
        }

        // Re-read `self.sources` after network wait so concurrent add/remove edits are preserved.
        var updatedSources = self.sources
        var didChangeAnySource = false

        for (url, result) in results {
            guard let idx = updatedSources.firstIndex(where: { $0.url == url }) else { continue }
            switch result {
            case .success(.updated(let source, let changed)):
                if changed || updatedSources[idx].source == nil {
                    updatedSources[idx].source = source
                    didChangeAnySource = true
                }
                updatedSources[idx].isLoading = false
                updatedSources[idx].error = nil
            case .success(.notModified):
                updatedSources[idx].isLoading = false
                updatedSources[idx].error = nil
            case .failure(let error):
                updatedSources[idx].isLoading = false
                updatedSources[idx].error = error.localizedDescription
            }
        }

        sources = updatedSources
        let hasLoadedSource = updatedSources.contains(where: { $0.source != nil })
        if didChangeAnySource || !isCatalogIndexBuilt || (isCatalogIndexEmpty && hasLoadedSource) {
            await rebuildCatalogIndexAndUpdates()
        } else {
            recomputeAvailableUpdates()
        }
    }

    private func scheduleIndexRebuild() {
        indexRebuildTaskGeneration &+= 1
        let token = indexRebuildTaskGeneration
        indexRebuildTask = Task { @MainActor [weak self] in
            await self?.rebuildCatalogIndexAndUpdates()
            if let self, self.indexRebuildTaskGeneration == token {
                self.indexRebuildTask = nil
            }
        }
    }

    private func rebuildCatalogIndexAndUpdates() async {
        indexGeneration += 1
        let generation = indexGeneration
        let snapshots = sources.compactMap { item -> AltStoreCatalogSourceSnapshot? in
            guard let source = item.source else { return nil }
            return AltStoreCatalogSourceSnapshot(
                url: item.url,
                displayName: item.displayName,
                iconURL: item.primaryIconURL,
                source: source
            )
        }

        let builtIndex = await Task.detached(priority: .utility) {
            AltStoreCatalogIndex.build(from: snapshots)
        }.value

        guard generation == indexGeneration else { return }
        catalogIndex = builtIndex
        isCatalogIndexBuilt = true
        recomputeAvailableUpdates()
    }

    private func refreshSource(url: URL) async {
        guard let index = sources.firstIndex(where: { $0.url == url }) else {
            return
        }
        sources[index].isLoading = true
        sources[index].error = nil
        do {
            enum SingleFetchOutcome: Sendable {
                case updated(AltStoreSource, changed: Bool)
                case notModified
            }

            let outcome = try await Task.detached(priority: .userInitiated) { () throws -> SingleFetchOutcome in
                let prevData = Self.cachedData(for: url)
                let prevMeta = Self.cachedMetadata(for: url)
                let fetchResult = try await AltStoreSourceLoader.loadConditional(
                    from: url,
                    etag: prevMeta?.etag,
                    lastModified: prevMeta?.lastModified,
                    hasCachedData: prevData != nil
                )
                switch fetchResult {
                case let .notModified(etag, lastModified):
                    Self.storeMetadata(
                        AltStoreSourceCacheMetadata(
                            lastRefreshedAt: Date(),
                            etag: etag ?? prevMeta?.etag,
                            lastModified: lastModified ?? prevMeta?.lastModified
                        ),
                        for: url
                    )
                    return .notModified
                case let .updated(loadedSource, loadedData, etag, lastModified):
                    let didChange = (prevData != loadedData)
                    if didChange {
                        Self.storeCache(loadedData, for: url)
                    }
                    Self.storeMetadata(
                        AltStoreSourceCacheMetadata(
                            lastRefreshedAt: Date(),
                            etag: etag,
                            lastModified: lastModified
                        ),
                        for: url
                    )
                    return .updated(loadedSource, changed: didChange)
                }
            }.value

            guard let sourceIndex = sources.firstIndex(where: { $0.url == url }) else {
                return
            }
            switch outcome {
            case .notModified:
                sources[sourceIndex].isLoading = false
            case .updated(let source, let changed):
                if changed || sources[sourceIndex].source == nil {
                    sources[sourceIndex].source = source
                }
                sources[sourceIndex].isLoading = false
            }
        } catch {
            if let sourceIndex = sources.firstIndex(where: { $0.url == url }) {
                sources[sourceIndex].error = error.localizedDescription
                sources[sourceIndex].isLoading = false
            }
        }
    }

    // MARK: - Update Detection & Version History

    func recomputeAvailableUpdates() {
        let sharedModel = DataManager.shared.model
        let installedApps = sharedModel.isHiddenAppUnlocked ? (sharedModel.apps + sharedModel.hiddenApps) : sharedModel.apps
        var candidates: [LCAppUpdateCandidate] = []

        for app in installedApps {
            guard let bundleId = app.appInfo.bundleIdentifier(), !bundleId.isEmpty, bundleId != "Unknown" else {
                continue
            }
            let preferredSourceURL = app.appInfo.sourceURL
            let installedMarketing = app.appInfo.lcInstalledMarketingVersion
            let installedBuild = app.appInfo.lcInstalledBuildVersion

            let matchingEntries = catalogIndex.sourceApps(forBundleId: bundleId)
            var bestMatch: (entry: AltStoreCatalogSourceAppEntry, version: AltStoreSourceAppVersion)? = nil

            for entry in matchingEntries {
                guard let latest = entry.sourceApp.latestVersion else {
                    continue
                }
                let matchesPreferredSource = preferredSourceURL == entry.sourceURL.absoluteString
                if let currentBest = bestMatch {
                    let currentBestIsPreferred = preferredSourceURL == currentBest.entry.sourceURL.absoluteString
                    if matchesPreferredSource && !currentBestIsPreferred {
                        bestMatch = (entry, latest)
                    } else if matchesPreferredSource == currentBestIsPreferred,
                              LCVersionComparator.isNewer(latest.version, build: latest.buildVersion, than: currentBest.version.version, build: currentBest.version.buildVersion) {
                        bestMatch = (entry, latest)
                    }
                } else {
                    bestMatch = (entry, latest)
                }
            }

            guard let bestMatch else { continue }
            guard LCVersionComparator.isNewer(bestMatch.version.version, build: bestMatch.version.buildVersion, than: installedMarketing, build: installedBuild) else {
                continue
            }

            if LCVersionComparator.matchesIgnoredKey(
                app.appInfo.ignoredUpdateVersion,
                version: bestMatch.version.version,
                build: bestMatch.version.buildVersion
            ) {
                continue
            }

            candidates.append(LCAppUpdateCandidate(
                id: app.appInfo.relativeBundlePath ?? bundleId,
                installedApp: app,
                sourceURL: bestMatch.entry.sourceURL,
                sourceName: bestMatch.entry.sourceName,
                sourceApp: bestMatch.entry.sourceApp,
                latestVersion: bestMatch.version,
                currentDisplayVersion: app.appInfo.lcInstalledDisplayVersion
            ))
        }

        availableUpdates = candidates
        updateCandidatesByAppId = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        updateCandidatesBySourceAndBundle = Dictionary(
            candidates.map {
                (Self.sourceBundleLookupKey(sourceURL: $0.sourceURL, bundleId: $0.sourceApp.bundleIdentifier), $0)
            },
            uniquingKeysWith: { first, _ in first }
        )
        installedAppsByBundleId = Dictionary(
            installedApps.compactMap { app -> (String, LCAppModel)? in
                guard let bid = app.appInfo.bundleIdentifier(), !bid.isEmpty else { return nil }
                return (bid.lowercased(), app)
            },
            uniquingKeysWith: { first, _ in first }
        )
    }

    static func sourceBundleLookupKey(sourceURL: URL, bundleId: String) -> String {
        "\(sourceURL.absoluteString)#\(bundleId.lowercased())"
    }

    func availableVersionCount(forBundleId bundleId: String) -> Int {
        catalogIndex.versionCount(forBundleId: bundleId)
    }

    func versionGroups(for app: LCAppModel) -> [LCAppVersionGroup] {
        guard let bundleId = app.appInfo.bundleIdentifier(), !bundleId.isEmpty, bundleId != "Unknown" else {
            return []
        }
        return catalogIndex.versionGroups(
            forBundleId: bundleId,
            installedVersion: app.appInfo.lcInstalledMarketingVersion,
            installedBuild: app.appInfo.lcInstalledBuildVersion,
            preferredSourceURL: app.appInfo.sourceURL,
            ignoredUpdateKey: app.appInfo.ignoredUpdateVersion
        )
    }

    func versionGroups(
        forBundleId bundleId: String,
        preferredSourceURL: URL?,
        installedApp: LCAppModel?
    ) -> [LCAppVersionGroup] {
        if let installedApp {
            return versionGroups(for: installedApp)
        }
        return catalogIndex.versionGroups(
            forBundleId: bundleId,
            installedVersion: nil,
            installedBuild: nil,
            preferredSourceURL: preferredSourceURL?.absoluteString,
            ignoredUpdateKey: nil
        )
    }

    func enqueueVersionInstall(
        _ offer: LCSourceVersionOffer,
        targetApp: LCAppModel?,
        ignoreUpdateKeyAfterInstall: String? = nil
    ) {
        let name = targetApp?.displayName ?? offer.sourceAppName
        LCDownloadManager.shared.enqueueAppDownload(
            url: offer.downloadURL,
            displayName: "\(name) \(offer.version)",
            iconURL: offer.appIconURL,
            sourceURL: offer.sourceURL.absoluteString,
            version: offer.version,
            buildVersion: offer.buildVersion,
            targetAppBundleId: offer.bundleIdentifier,
            targetRelativePath: targetApp?.appInfo.relativeBundlePath,
            ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall,
            expectedBytes: offer.size
        )
    }

    func unignoreUpdate(for app: LCAppModel) {
        app.appInfo.ignoredUpdateVersion = nil
        recomputeAvailableUpdates()
    }

    func updateCandidate(for app: LCAppModel) -> LCAppUpdateCandidate? {
        let key = app.appInfo.relativeBundlePath ?? app.bundleIdentifier
        return updateCandidatesByAppId[key]
    }

    func updateCandidate(for sourceApp: AltStoreSourceApp, in sourceURL: URL) -> LCAppUpdateCandidate? {
        updateCandidatesBySourceAndBundle[Self.sourceBundleLookupKey(sourceURL: sourceURL, bundleId: sourceApp.bundleIdentifier)]
    }

    func installedApp(matching sourceApp: AltStoreSourceApp) -> LCAppModel? {
        let key = sourceApp.bundleIdentifier.lowercased()
        if let cached = installedAppsByBundleId[key] {
            return cached
        }
        let all = DataManager.shared.model.isHiddenAppUnlocked
            ? (DataManager.shared.model.apps + DataManager.shared.model.hiddenApps)
            : DataManager.shared.model.apps
        guard installedAppsByBundleId.count != all.count else { return nil }
        return all.first {
            ($0.appInfo.bundleIdentifier() ?? "").caseInsensitiveCompare(sourceApp.bundleIdentifier) == .orderedSame
        }
    }

    func enqueueUpdate(_ candidate: LCAppUpdateCandidate) {
        LCDownloadManager.shared.enqueueAppDownload(
            url: candidate.latestVersion.downloadURL,
            displayName: "\(candidate.installedApp.displayName) \(candidate.latestVersion.version)",
            iconURL: candidate.sourceApp.iconURL,
            sourceURL: candidate.sourceURL.absoluteString,
            version: candidate.latestVersion.version,
            buildVersion: candidate.latestVersion.buildVersion,
            targetAppBundleId: candidate.sourceApp.bundleIdentifier,
            targetRelativePath: candidate.installedApp.appInfo.relativeBundlePath,
            expectedBytes: candidate.latestVersion.size
        )
    }

    func enqueueUpdateAll() {
        for candidate in availableUpdates {
            enqueueUpdate(candidate)
        }
    }

    func ignoreUpdate(_ candidate: LCAppUpdateCandidate) {
        candidate.installedApp.appInfo.ignoredUpdateVersion = candidate.updateKey
        recomputeAvailableUpdates()
    }

    // MARK: - Persistence & Cache

    private func persistSources() {
        let urls = sources.map { $0.url.absoluteString }
        UserDefaults.standard.set(urls, forKey: defaultsKey)
    }

    func normalizeSourceURL(from rawValue: String) -> URL? {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed)
        }
        if let url = URL(string: trimmed), let scheme = url.scheme, !scheme.isEmpty {
            return url
        }
        if let httpsURL = URL(string: "https://\(trimmed)") {
            return httpsURL
        }
        return nil
    }
}

private struct AltStoreSourceCacheMetadata: Codable, Sendable {
    var lastRefreshedAt: Date
    var etag: String?
    var lastModified: String?
}

private extension AltStoreSourcesViewModel {
    nonisolated private static let cacheDirectoryName = "AltStoreSourceCache"

    nonisolated static func cachedData(for url: URL) -> Data? {
        guard let fileURL = cacheFileURL(for: url) else { return nil }
        return try? Data(contentsOf: fileURL)
    }

    nonisolated static func cachedMetadata(for url: URL) -> AltStoreSourceCacheMetadata? {
        guard let fileURL = metadataFileURL(for: url),
              let data = try? Data(contentsOf: fileURL) else {
            return nil
        }
        return try? JSONDecoder().decode(AltStoreSourceCacheMetadata.self, from: data)
    }

    nonisolated static func storeCache(_ data: Data, for url: URL) {
        Task.detached(priority: .background) {
            guard let fileURL = cacheFileURL(for: url) else { return }
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    nonisolated static func storeMetadata(_ metadata: AltStoreSourceCacheMetadata, for url: URL) {
        Task.detached(priority: .background) {
            guard let fileURL = metadataFileURL(for: url),
                  let data = try? JSONEncoder().encode(metadata) else {
                return
            }
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    nonisolated static func cacheFileURL(for url: URL) -> URL? {
        guard let directory = ensureCacheDirectory() else { return nil }
        let fileName = cacheFileName(for: url)
        return directory.appendingPathComponent(fileName)
    }

    nonisolated static func metadataFileURL(for url: URL) -> URL? {
        guard let directory = ensureCacheDirectory() else { return nil }
        return directory.appendingPathComponent("\(cacheHash(for: url)).meta.json")
    }

    nonisolated static func ensureCacheDirectory() -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent(cacheDirectoryName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                return nil
            }
        }
        return directory
    }

    nonisolated static func cacheHash(for url: URL) -> String {
        let data = Data(url.absoluteString.utf8)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func cacheFileName(for url: URL) -> String {
        "\(cacheHash(for: url)).json"
    }

    nonisolated static func removeCache(for url: URL) {
        if let fileURL = cacheFileURL(for: url) {
            try? FileManager.default.removeItem(at: fileURL)
        }
        if let metaURL = metadataFileURL(for: url) {
            try? FileManager.default.removeItem(at: metaURL)
        }
    }
}
