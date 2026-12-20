//
//  LCAltStoreSourcesView.swift
//  LiveContainerSwiftUI
//
//  Created by Stephen B on 2025/2/15.
//

import CryptoKit
import Foundation
import ImageIO
import os
import SwiftUI
import UIKit

struct AltStoreSourceAppVersion: Identifiable, Hashable, Sendable {
    let id = UUID()
    let version: String
    let buildVersion: String?
    let releaseDate: Date?
    let localizedDescription: String?
    let downloadURL: URL
    let size: Int64?
}

struct AltStoreSourceApp: Identifiable, Hashable, Sendable {
    let id = UUID()
    let name: String
    let bundleIdentifier: String
    let developerName: String?
    let subtitle: String?
    let description: String?
    let iconURL: URL?
    let tintColor: Color?
    let screenshots: [URL]
    let versions: [AltStoreSourceAppVersion]
    let latestVersion: AltStoreSourceAppVersion?
    let isBeta: Bool
}

struct AltStoreSource: Identifiable, Hashable, Sendable {
    let id = UUID()
    let name: String
    let identifier: String?
    let subtitle: String?
    let description: String?
    let iconURL: URL?
    let headerURL: URL?
    let tintColor: Color?
    let website: URL?
    let apps: [AltStoreSourceApp]
}

struct LCAppUpdateCandidate: Identifiable, Hashable, Sendable {
    let id: String
    let installedApp: LCAppModel
    let sourceURL: URL
    let sourceName: String
    let sourceApp: AltStoreSourceApp
    let latestVersion: AltStoreSourceAppVersion
    let currentDisplayVersion: String

    var latestDisplayVersion: String {
        if let build = latestVersion.buildVersion, !build.isEmpty {
            return "\(latestVersion.version) (\(build))"
        }
        return latestVersion.version
    }

    var updateKey: String {
        "\(latestVersion.version)#\(latestVersion.buildVersion ?? "")"
    }
}

private struct AltStoreSourceResponse: Decodable, Sendable {
    let name: String?
    let identifier: String?
    let subtitle: String?
    let description: String?
    let iconURL: String?
    let headerURL: String?
    let tintColor: String?
    let website: String?
    let apps: [AltStoreSourceAppResponse]?
}

private struct AltStoreSourceAppResponse: Decodable, Sendable {
    let beta: Bool?
    let name: String?
    let bundleIdentifier: String?
    let developerName: String?
    let subtitle: String?
    let version: String?
    let buildVersion: String?
    let versionDate: String?
    let versionDescription: String?
    let downloadURL: String?
    let size: Int64?
    let localizedDescription: String?
    let iconURL: String?
    let tintColor: String?
    let screenshotURLs: [String]?
    let versions: [AltStoreSourceAppVersionResponse]?

    enum CodingKeys: String, CodingKey {
        case beta, name, bundleIdentifier, developerName, subtitle
        case version, buildVersion, buildNumber
        case versionDate, versionDescription, downloadURL, size
        case localizedDescription, iconURL, tintColor, screenshotURLs, versions
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        beta = try container.decodeIfPresent(Bool.self, forKey: .beta)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        bundleIdentifier = try container.decodeIfPresent(String.self, forKey: .bundleIdentifier)
        developerName = try container.decodeIfPresent(String.self, forKey: .developerName)
        subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        buildVersion = container.lcDecodeFlexibleString(forKey: .buildVersion)
            ?? container.lcDecodeFlexibleString(forKey: .buildNumber)
        versionDate = try container.decodeIfPresent(String.self, forKey: .versionDate)
        versionDescription = try container.decodeIfPresent(String.self, forKey: .versionDescription)
        downloadURL = try container.decodeIfPresent(String.self, forKey: .downloadURL)
        size = container.lcDecodeFlexibleInt64(forKey: .size)
        localizedDescription = try container.decodeIfPresent(String.self, forKey: .localizedDescription)
        iconURL = try container.decodeIfPresent(String.self, forKey: .iconURL)
        tintColor = try container.decodeIfPresent(String.self, forKey: .tintColor)
        screenshotURLs = try container.decodeIfPresent([String].self, forKey: .screenshotURLs)
        versions = try container.decodeIfPresent([AltStoreSourceAppVersionResponse].self, forKey: .versions)
    }
}

private struct AltStoreSourceAppVersionResponse: Decodable, Sendable {
    let version: String?
    let buildVersion: String?
    let date: String?
    let localizedDescription: String?
    let downloadURL: String?
    let size: Int64?

    enum CodingKeys: String, CodingKey {
        case version
        case buildVersion
        case buildNumber
        case date
        case localizedDescription
        case downloadURL
        case size
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        buildVersion = container.lcDecodeFlexibleString(forKey: .buildVersion)
            ?? container.lcDecodeFlexibleString(forKey: .buildNumber)
        date = try container.decodeIfPresent(String.self, forKey: .date)
        localizedDescription = try container.decodeIfPresent(String.self, forKey: .localizedDescription)
        downloadURL = try container.decodeIfPresent(String.self, forKey: .downloadURL)
        size = container.lcDecodeFlexibleInt64(forKey: .size)
    }
}

private extension KeyedDecodingContainer {
    func lcDecodeFlexibleString(forKey key: K) -> String? {
        if let str = try? decodeIfPresent(String.self, forKey: key) {
            return str
        }
        if let num = try? decodeIfPresent(Int.self, forKey: key) {
            return String(num)
        }
        return nil
    }

    func lcDecodeFlexibleInt64(forKey key: K) -> Int64? {
        if let num = try? decodeIfPresent(Int64.self, forKey: key) {
            return num
        }
        if let str = try? decodeIfPresent(String.self, forKey: key) {
            return Int64(str.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }
}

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

enum AltStoreSourceLoader {
    enum ConditionalFetchResult: Sendable {
        case updated(AltStoreSource, Data, etag: String?, lastModified: String?)
        case notModified(etag: String?, lastModified: String?)
    }

    private enum DateParsing {
        private static let lock = NSLock()
        private nonisolated(unsafe) static let isoFormatter = ISO8601DateFormatter()
        private nonisolated(unsafe) static let fractionalISOFormatter: ISO8601DateFormatter = {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }()
        private static let shortFormatter: DateFormatter = {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            return formatter
        }()

        static func parse(_ value: String?) -> Date? {
            guard let value, !value.isEmpty else { return nil }
            return lock.withLock {
                if let isoDate = isoFormatter.date(from: value) {
                    return isoDate
                }
                if let fractionalDate = fractionalISOFormatter.date(from: value) {
                    return fractionalDate
                }
                return shortFormatter.date(from: value)
            }
        }
    }

    static func load(from url: URL) async throws -> (AltStoreSource, Data) {
        let (data, response) = try await URLSession.shared.data(from: url)
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            throw NSError(domain: "AltStoreSource", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode)"])
        }
        let source = try decode(from: data, baseURL: url)
        return (source, data)
    }

    static func loadConditional(
        from url: URL,
        etag: String?,
        lastModified: String?,
        hasCachedData: Bool
    ) async throws -> ConditionalFetchResult {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if hasCachedData {
            if let etag, !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let lastModified, !lastModified.isEmpty {
                request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
            }
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        if let httpResponse = response as? HTTPURLResponse {
            let responseETag = httpResponse.value(forHTTPHeaderField: "ETag")
            let responseLastModified = httpResponse.value(forHTTPHeaderField: "Last-Modified")
            if httpResponse.statusCode == 304 && hasCachedData {
                return .notModified(etag: responseETag, lastModified: responseLastModified)
            }
            if !(200...299).contains(httpResponse.statusCode) {
                throw NSError(
                    domain: "AltStoreSource",
                    code: httpResponse.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode)"]
                )
            }
            let source = try decode(from: data, baseURL: url)
            return .updated(source, data, etag: responseETag, lastModified: responseLastModified)
        }
        let source = try decode(from: data, baseURL: url)
        return .updated(source, data, etag: nil, lastModified: nil)
    }

    static func decode(from data: Data, baseURL: URL) throws -> AltStoreSource {
        try decodeSource(from: data, baseURL: baseURL)
    }

    private static func decodeSource(from data: Data, baseURL: URL) throws -> AltStoreSource {
        let decoder = JSONDecoder()
        let response = try decoder.decode(AltStoreSourceResponse.self, from: data)
        guard let name = response.name else {
            throw NSError(domain: "AltStoreSource", code: 0, userInfo: [NSLocalizedDescriptionKey: "lc.sources.error.malformed".loc])
        }
        let apps = (response.apps ?? []).compactMap { appResponse in
            buildApp(
                from: appResponse,
                baseURL: baseURL,
                fallbackTint: response.tintColor
            )
        }
        return AltStoreSource(
            name: name,
            identifier: response.identifier,
            subtitle: response.subtitle,
            description: response.description,
            iconURL: url(for: response.iconURL, baseURL: baseURL),
            headerURL: url(for: response.headerURL, baseURL: baseURL),
            tintColor: color(from: response.tintColor),
            website: url(for: response.website, baseURL: baseURL),
            apps: apps
        )
    }

    private static func buildApp(
        from response: AltStoreSourceAppResponse,
        baseURL: URL,
        fallbackTint: String?
    ) -> AltStoreSourceApp? {
        guard let name = response.name,
              let bundleIdentifier = response.bundleIdentifier else {
            return nil
        }

        let parsedVersions = buildVersions(from: response, baseURL: baseURL)
        let resolvedVersions: [AltStoreSourceAppVersion]
        if !parsedVersions.isEmpty {
            resolvedVersions = parsedVersions.sorted { lhs, rhs in
                let cmp = LCVersionComparator.compareForSorting(lhs.version, build: lhs.buildVersion, to: rhs.version, build: rhs.buildVersion)
                if cmp != .orderedSame {
                    return cmp == .orderedDescending
                }
                let lDate = lhs.releaseDate ?? .distantPast
                let rDate = rhs.releaseDate ?? .distantPast
                if lDate != rDate {
                    return lDate > rDate
                }
                return lhs.downloadURL.absoluteString < rhs.downloadURL.absoluteString
            }
        } else if let legacy = buildLegacyVersion(from: response, baseURL: baseURL) {
            resolvedVersions = [legacy]
        } else {
            resolvedVersions = []
        }

        return AltStoreSourceApp(
            name: name,
            bundleIdentifier: bundleIdentifier,
            developerName: response.developerName,
            subtitle: response.subtitle,
            description: response.localizedDescription ?? response.versionDescription,
            iconURL: url(for: response.iconURL, baseURL: baseURL),
            tintColor: color(from: response.tintColor ?? fallbackTint),
            screenshots: (response.screenshotURLs ?? []).compactMap { url(for: $0, baseURL: baseURL) },
            versions: resolvedVersions,
            latestVersion: resolvedVersions.first,
            isBeta: response.beta ?? false
        )
    }

    private static func buildVersions(
        from response: AltStoreSourceAppResponse,
        baseURL: URL
    ) -> [AltStoreSourceAppVersion] {
        guard let versions = response.versions else { return [] }
        return versions.compactMap { version in
            guard let versionString = version.version,
                  let downloadURLString = version.downloadURL,
                  let downloadURL = url(for: downloadURLString, baseURL: baseURL) else {
                return nil
            }
            return AltStoreSourceAppVersion(
                version: versionString,
                buildVersion: version.buildVersion,
                releaseDate: DateParsing.parse(version.date),
                localizedDescription: version.localizedDescription,
                downloadURL: downloadURL,
                size: version.size
            )
        }
    }

    private static func buildLegacyVersion(
        from response: AltStoreSourceAppResponse,
        baseURL: URL
    ) -> AltStoreSourceAppVersion? {
        guard let versionString = response.version,
              let downloadURLString = response.downloadURL,
              let downloadURL = url(for: downloadURLString, baseURL: baseURL) else {
            return nil
        }
        return AltStoreSourceAppVersion(
            version: versionString,
            buildVersion: response.buildVersion,
            releaseDate: DateParsing.parse(response.versionDate),
            localizedDescription: response.versionDescription ?? response.localizedDescription,
            downloadURL: downloadURL,
            size: response.size
        )
    }

    private static func url(for string: String?, baseURL: URL) -> URL? {
        guard let string = string, !string.isEmpty else { return nil }
        if let absoluteURL = URL(string: string), absoluteURL.scheme != nil {
            return absoluteURL
        }
        return URL(string: string, relativeTo: baseURL)?.absoluteURL
    }

    private static func color(from hex: String?) -> Color? {
        guard let hex = hex else { return nil }
        return Color(hexString: hex)
    }
}

private extension Color {
    init?(hexString: String) {
        var cleaned = hexString.trimmingCharacters(in: .whitespacesAndNewlines)
        cleaned = cleaned.replacingOccurrences(of: "#", with: "")

        if cleaned.count == 3 {
            var expanded = ""
            for character in cleaned {
                expanded.append(character)
                expanded.append(character)
            }
            cleaned = expanded
        }

        if cleaned.count == 6 {
            cleaned.append("FF")
        }

        guard cleaned.count == 8,
              let value = UInt64(cleaned, radix: 16) else {
            return nil
        }

        let red = Double((value & 0xFF00_0000) >> 24) / 255.0
        let green = Double((value & 0x00FF_0000) >> 16) / 255.0
        let blue = Double((value & 0x0000_FF00) >> 8) / 255.0
        let alpha = Double(value & 0x0000_00FF) / 255.0

        self = Color(red: red, green: green, blue: blue, opacity: alpha)
    }
}

struct LCSourcesView: View {
    @ObservedObject private var viewModel = AltStoreSourcesViewModel.shared
    @State private var errorMessage: String?
    @State private var sourcePendingRemoval: AltStoreSourcesViewModel.SourceItem?
    @StateObject private var searchContext: SearchContext = SearchContext()
    @State private var expandedSources: Set<URL> = []
    @State private var isManagingSources = false
    @State private var versionHistoryTarget: LCVersionHistoryTarget?

    @EnvironmentObject private var sharedModel: SharedModel
    @EnvironmentObject private var downloadManager: LCDownloadManager

    @State private var isViewAppeared = false

    var body: some View {
        sourcesNavigationStack
            .alert("lc.common.error".loc, item: $errorMessage) { _ in
                Button("lc.common.ok".loc, role: .cancel) {}
            } message: { message in
                Text(message)
            }
            .confirmationDialog(
                "lc.sources.removeConfirmation.title".loc,
                item: $sourcePendingRemoval,
                titleVisibility: .visible
            ) { source in
                Button("lc.common.remove".loc, role: .destructive) {
                    viewModel.removeSource(source)
                }
                Button("lc.common.cancel".loc, role: .cancel) {}
            } message: { source in
                Text("lc.sources.removeConfirmation.message %@".localizeWithFormat(source.displayName))
            }
            .sheet(isPresented: $isManagingSources) {
                ManageSourcesSheet(
                    viewModel: viewModel,
                    isPresented: $isManagingSources,
                    onAdd: { rawValue in
                        await handleAddSource(rawValue)
                    }
                )
                .presentationDetents([.large])
            }
            .sheet(item: $versionHistoryTarget) { target in
                LCAppVersionsView(target: target, isPresentedAsSheet: true)
                    .presentationDetents([.large])
            }
    }

    private var sourcesNavigationStack: some View {
        NavigationStack {
            Group {
                if viewModel.sources.isEmpty {
                    emptySourcesPlaceholder
                } else {
                    sourcesScrollContent
                }
            }
            .navigationTitle("lc.tabView.sources".loc)
            .toolbar {
                sourcesToolbar
            }
        }
        .searchable(text: $searchContext.query, placement: .navigationBarDrawer(displayMode: .always))
        .onAppear {
            if sharedModel.selectedTab == .sources {
                viewModel.loadSourcesIfNeeded()
            }
            if !isViewAppeared {
                guard sharedModel.selectedTab == .sources, let link = sharedModel.deepLink else { return }
                sharedModel.deepLink = nil
                handleURL(url: link)
                isViewAppeared = true
            }
        }
        .onChange(of: sharedModel.selectedTab) { _, tab in
            if tab == .sources {
                viewModel.loadSourcesIfNeeded()
            }
        }
        .onChange(of: viewModel.sources) { _, newSources in
            let newSet = Set(newSources.map { $0.id })
            expandedSources = expandedSources.intersection(newSet)
        }
        .onChange(of: sharedModel.deepLink) { _, link in
            guard sharedModel.selectedTab == .sources, let link else { return }
            sharedModel.deepLink = nil
            handleURL(url: link)
        }
    }

    private var emptySourcesPlaceholder: some View {
        VStack(spacing: 12) {
            Image(systemName: "link.badge.plus")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("lc.sources.empty".loc)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    private var sourcesScrollContent: some View {
        let filteredRows = viewModel.sources.map { item in
            (item: item, apps: filteredApps(for: item))
        }
        let totalCount = filteredRows.reduce(0) { $0 + $1.apps.count }

        let allInstalledApps = sharedModel.isHiddenAppUnlocked
            ? (sharedModel.apps + sharedModel.hiddenApps)
            : sharedModel.apps
        let installedAppsByBundleId = Dictionary(
            allInstalledApps.compactMap { app -> (String, LCAppModel)? in
                guard let bid = app.appInfo.bundleIdentifier(), !bid.isEmpty else { return nil }
                return (bid.lowercased(), app)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let updateCandidatesByKey = Dictionary(
            viewModel.availableUpdates.map {
                (AltStoreSourcesViewModel.sourceBundleLookupKey(sourceURL: $0.sourceURL, bundleId: $0.sourceApp.bundleIdentifier), $0)
            },
            uniquingKeysWith: { first, _ in first }
        )

        return ScrollView {
            LazyVStack(spacing: 16) {
                if !viewModel.availableUpdates.isEmpty {
                    updatesSummaryBanner
                        .padding(.horizontal)
                }

                ForEach(filteredRows, id: \.item.id) { row in
                    sourceRowView(
                        for: row.item,
                        filteredApps: row.apps,
                        installedAppsByBundleId: installedAppsByBundleId,
                        updateCandidatesByKey: updateCandidatesByKey
                    )
                }

                if totalCount == 0 {
                    VStack(spacing: 8) {
                        Text("lc.sources.section.noApps".loc)
                            .foregroundStyle(.gray)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: 160, alignment: .center)
                    .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .refreshable {
            await viewModel.refreshAllSources(force: true)
        }
    }

    private func sourceRowView(
        for item: AltStoreSourcesViewModel.SourceItem,
        filteredApps apps: [AltStoreSourceApp],
        installedAppsByBundleId: [String: LCAppModel],
        updateCandidatesByKey: [String: LCAppUpdateCandidate]
    ) -> some View {
        AltStoreSourceSectionView(
            item: item,
            filteredApps: apps,
            isFiltering: isFiltering,
            isExpanded: expandedSources.contains(item.id),
            installedAppsByBundleId: installedAppsByBundleId,
            updateCandidatesByKey: updateCandidatesByKey,
            onRefresh: { Task { await viewModel.refreshSource(item) } },
            onInstall: { sourceApp in
                install(app: sourceApp, from: item)
            },
            onShowVersions: { sourceApp in
                let installed = installedAppsByBundleId[sourceApp.bundleIdentifier.lowercased()]
                    ?? viewModel.installedApp(matching: sourceApp)
                versionHistoryTarget = LCVersionHistoryTarget(
                    sourceApp: sourceApp,
                    sourceURL: item.url,
                    installedApp: installed
                )
            },
            onRemove: { sourcePendingRemoval = item },
            toggleExpanded: { toggleExpansion(for: item.id) }
        )
        .padding(.horizontal)
        .animation(.easeInOut, value: apps.count)
    }

    @ToolbarContentBuilder
    private var sourcesToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if viewModel.isRefreshingAll {
                ProgressView()
            } else {
                Button("lc.sources.refreshAll".loc, systemImage: "arrow.clockwise") {
                    Task { await viewModel.refreshAllSources(force: true) }
                }
            }
        }
        ToolbarItem(placement: .topBarPinnedTrailing) {
            Button("lc.sources.addSource".loc, systemImage: "plus") {
                isManagingSources = true
            }
        }
    }

    private var updatesSummaryBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("\(viewModel.availableUpdates.count) Updates Available", systemImage: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.headline)
                Spacer()
                Button {
                    viewModel.enqueueUpdateAll()
                } label: {
                    Text("Update All")
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(viewModel.availableUpdates) { candidate in
                        HStack(spacing: 8) {
                            Text(candidate.installedApp.displayName)
                                .font(.caption.bold())
                            Text("→ \(candidate.latestVersion.version)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Button {
                                viewModel.enqueueUpdate(candidate)
                            } label: {
                                Image(systemName: "arrow.down.circle.fill")
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(.secondary.opacity(0.15), in: .capsule)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .padding()
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5)
        }
    }

    private var isFiltering: Bool {
        !searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func filteredApps(for item: AltStoreSourcesViewModel.SourceItem) -> [AltStoreSourceApp] {
        guard let source = item.source else { return [] }
        let query = searchContext.debouncedQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return source.apps
        }
        let lower = query.lowercased()
        return source.apps.filter { app in
            app.name.lowercased().contains(lower) ||
            app.bundleIdentifier.lowercased().contains(lower) ||
            (app.developerName?.lowercased().contains(lower) ?? false) ||
            (app.subtitle?.lowercased().contains(lower) ?? false)
        }
    }

    @MainActor
    private func handleAddSource(_ rawValue: String) async -> Bool {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let error = await viewModel.addSource(from: trimmed)
        if let error {
            errorMessage = error
            return false
        }
        return true
    }

    @MainActor
    private func install(app: AltStoreSourceApp, from sourceItem: AltStoreSourcesViewModel.SourceItem) {
        guard let latest = app.latestVersion else {
            errorMessage = "lc.sources.error.missingDownload".loc
            return
        }
        let existing = viewModel.installedApp(matching: app)
        downloadManager.enqueueAppDownload(
            url: latest.downloadURL,
            displayName: "\(app.name) \(latest.version)",
            iconURL: app.iconURL,
            sourceURL: sourceItem.url.absoluteString,
            version: latest.version,
            buildVersion: latest.buildVersion,
            targetAppBundleId: app.bundleIdentifier,
            targetRelativePath: existing?.appInfo.relativeBundlePath,
            expectedBytes: latest.size
        )
    }

    private func toggleExpansion(for id: URL) {
        withAnimation(.easeInOut) {
            if expandedSources.contains(id) {
                expandedSources.remove(id)
            } else {
                expandedSources.insert(id)
            }
        }
    }

    func handleURL(url: URL) {
        if url.host == "source",
           let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let sourceUrl = components.queryItems?.first(where: { $0.name == "url" })?.value {
            DataManager.shared.model.selectedTab = .sources
            Task { await handleAddSource(sourceUrl) }
        }
    }
}

private struct ManageSourcesSheet: View {
    @ObservedObject var viewModel: AltStoreSourcesViewModel
    @Binding var isPresented: Bool
    let onAdd: (String) async -> Bool

    @State private var manualSourceValue = ""
    @State private var isAddingManual = false
    @State private var sourcePendingRemoval: AltStoreSourcesViewModel.SourceItem?
    @FocusState private var isManualFieldFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if viewModel.sources.isEmpty {
                        Text("lc.sources.empty".loc)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(viewModel.sources, id: \.id) { item in
                            HStack(alignment: .top, spacing: 12) {
                                SourceIconView(url: resolvedIconURL(for: item), pointSize: 36)
                                    .frame(width: 36, height: 36)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.displayName)
                                        .bold()
                                    Text(item.url.absoluteString)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    sourcePendingRemoval = item
                                } label: {
                                    Label("lc.sources.removeSource".loc, systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    Text("lc.sources.manage.current".loc)
                }

                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("https://example.com/source.json", text: $manualSourceValue)
                            .textContentType(.URL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .focused($isManualFieldFocused)

                        Button {
                            attemptManualAdd()
                        } label: {
                            if isAddingManual {
                                ProgressView()
                                    .frame(maxWidth: .infinity)
                            } else {
                                Text("lc.sources.addSource".loc)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.glassProminent)
                        .disabled(manualSourceValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isAddingManual)
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("lc.sources.manage.manual".loc)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("lc.sources.addSource".loc)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("lc.common.close".loc) {
                        isPresented = false
                    }
                }
            }
        }
        .confirmationDialog(
            "lc.sources.removeConfirmation.title".loc,
            isPresented: Binding<Bool>(
                get: { sourcePendingRemoval != nil },
                set: { if !$0 { sourcePendingRemoval = nil } }
            ),
            presenting: sourcePendingRemoval
        ) { item in
            Button("lc.common.remove".loc, role: .destructive) {
                viewModel.removeSource(item)
                sourcePendingRemoval = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                sourcePendingRemoval = nil
            }
        } message: { item in
            Text("lc.sources.removeConfirmation.message %@".localizeWithFormat(item.displayName))
        }
    }

    private func resolvedIconURL(for item: AltStoreSourcesViewModel.SourceItem) -> URL? {
        if let icon = item.primaryIconURL {
            return icon
        }
        return viewModel.sources.first(where: { $0.url == item.url })?.primaryIconURL
    }

    private func attemptManualAdd() {
        let trimmed = manualSourceValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isAddingManual else { return }
        isAddingManual = true
        Task {
            let success = await onAdd(trimmed)
            if success {
                manualSourceValue = ""
                isManualFieldFocused = false
            }
            isAddingManual = false
        }
    }
}

private struct AltStoreSourceSectionView: View {
    let item: AltStoreSourcesViewModel.SourceItem
    let filteredApps: [AltStoreSourceApp]
    let isFiltering: Bool
    let isExpanded: Bool
    let installedAppsByBundleId: [String: LCAppModel]
    let updateCandidatesByKey: [String: LCAppUpdateCandidate]
    let onRefresh: () -> Void
    let onInstall: (AltStoreSourceApp) -> Void
    let onShowVersions: (AltStoreSourceApp) -> Void
    let onRemove: () -> Void
    let toggleExpanded: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Button(action: toggleExpanded) {
                    HStack(spacing: 10) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .foregroundStyle(.secondary)
                        SourceIconView(url: item.primaryIconURL, pointSize: 36)
                            .frame(width: 36, height: 36)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        Text(item.source?.name ?? item.displayName)
                            .font(.system(.title2).bold())
                    }
                }
                .buttonStyle(.plain)
                Spacer()
                if item.isLoading {
                    ProgressView()
                } else {
                    Menu {
                        Button("lc.sources.refresh".loc, systemImage: "arrow.clockwise", action: onRefresh)
                        Button("lc.sources.removeSource".loc, systemImage: "trash", role: .destructive, action: onRemove)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .imageScale(.large)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let subtitle = item.source?.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if item.source == nil, let host = item.url.host {
                Text(host)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if let error = item.error {
                VStack(alignment: .leading, spacing: 6) {
                    Text("lc.sources.section.error".loc)
                        .font(.subheadline)
                        .bold()
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("lc.sources.refresh".loc, action: onRefresh)
                        .font(.footnote)
                }
                .padding()
                .background(Color(uiColor: UIColor.secondarySystemBackground), in: .rect(cornerRadius: 18))
            } else if let source = item.source, isExpanded || isFiltering {
                LazyVStack(spacing: 12) {
                    ForEach(filteredApps[0..<min(50, filteredApps.count)]) { app in
                        let bundleKey = app.bundleIdentifier.lowercased()
                        let updateKey = AltStoreSourcesViewModel.sourceBundleLookupKey(sourceURL: item.url, bundleId: app.bundleIdentifier)
                        LCSourceAppBanner(
                            app: app,
                            source: source,
                            sourceURL: item.url,
                            installedApp: installedAppsByBundleId[bundleKey],
                            updateCandidate: updateCandidatesByKey[updateKey],
                            installAction: onInstall,
                            versionsAction: onShowVersions
                        )
                    }
                    if filteredApps.isEmpty {
                        if source.apps.isEmpty || isFiltering {
                            Text("lc.sources.section.noApps".loc)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } else if filteredApps.count > 50 {
                        Text("lc.sources.section.tooManyApps".loc)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            } else if item.isLoading {
                ProgressView("lc.sources.loading".loc)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct LCSourceAppBanner: View {
    let app: AltStoreSourceApp
    let source: AltStoreSource
    let sourceURL: URL
    let installedApp: LCAppModel?
    let updateCandidate: LCAppUpdateCandidate?
    let installAction: (AltStoreSourceApp) -> Void
    let versionsAction: (AltStoreSourceApp) -> Void

    @ObservedObject private var sourcesVM = AltStoreSourcesViewModel.shared
    @EnvironmentObject private var downloadManager: LCDownloadManager
    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) private var dynamicColors = true
    @Environment(\.colorScheme) var colorScheme

    private var primaryColor: Color {
        guard dynamicColors else { return Color("FontColor") }
        return app.tintColor ?? source.tintColor ?? Color("FontColor")
    }

    private var textColor: Color {
        _ = colorScheme == .dark
        let color = dynamicColors ? primaryColor : Color("FontColor")
        return color.readableTextColor()
    }

    private var backgroundColor: Color {
        dynamicColors ? primaryColor.opacity(0.5) : Color("AppBannerBG")
    }

    private var metadataText: String {
        guard let latest = app.latestVersion else {
            return app.bundleIdentifier
        }
        let versionPart: String
        if let build = latest.buildVersion, !build.isEmpty {
            versionPart = "\(latest.version) (\(build))"
        } else {
            versionPart = latest.version
        }
        let count = sourcesVM.availableVersionCount(forBundleId: app.bundleIdentifier)
        if count > 1 {
            return "\(versionPart) • \(count) versions • \(app.bundleIdentifier)"
        }
        return "\(versionPart) • \(app.bundleIdentifier)"
    }

    private var subtitleText: String {
        if let subtitle = app.subtitle, !subtitle.isEmpty {
            return subtitle
        }
        return app.developerName ?? ""
    }

    var body: some View {
        let activeTask = app.latestVersion.flatMap { downloadManager.activeTask(forURL: $0.downloadURL) }
            ?? installedApp?.appInfo.relativeBundlePath.flatMap { downloadManager.activeTask(forTargetId: $0) }
            ?? downloadManager.activeTask(forTargetId: app.bundleIdentifier)
        let latestIsOlderThanInstalled: Bool = {
            guard let installedApp, let latest = app.latestVersion else { return false }
            return LCVersionComparator.compare(
                latest.version,
                build: latest.buildVersion,
                to: installedApp.appInfo.lcInstalledMarketingVersion,
                build: installedApp.appInfo.lcInstalledBuildVersion
            ) == .orderedAscending
        }()

        HStack {
            HStack(alignment: .center, spacing: 12) {
                SourceIconView(url: app.iconURL, pointSize: 60)
                    .frame(width: 60, height: 60)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(app.name)
                            .font(.system(size: 16)).bold()
                            .lineLimit(1)
                        if app.isBeta {
                            LCStatusPill(
                                text: "BETA",
                                tint: .orange,
                                font: .system(size: 9, weight: .heavy),
                                horizontalPadding: 6,
                                verticalPadding: 3
                            )
                        }
                    }
                    Text(metadataText)
                        .font(.system(size: 12))
                        .foregroundStyle(textColor)
                        .lineLimit(1)
                    if !subtitleText.isEmpty {
                        Text(subtitleText)
                            .font(.system(size: 11))
                            .foregroundStyle(textColor)
                            .lineLimit(1)
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                versionsAction(app)
            }
            Spacer()

            if let activeTask {
                if case .installing = activeTask.state {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.horizontal, 12)
                } else {
                    LCSourceDownloadProgressButton(task: activeTask)
                }
            } else if updateCandidate != nil {
                Button {
                    installAction(app)
                } label: {
                    Text("lc.appBanner.update".loc)
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            } else if installedApp != nil {
                if latestIsOlderThanInstalled {
                    Button {
                        versionsAction(app)
                    } label: {
                        Text("Versions")
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                } else {
                    Button {
                        installAction(app)
                    } label: {
                        Text("Reinstall")
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .buttonStyle(.glass)
                    .controlSize(.small)
                }
            } else {
                Button {
                    installAction(app)
                } label: {
                    Text("lc.common.install".loc)
                        .lineLimit(1)
                        .fixedSize()
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
        .padding()
        .frame(minHeight: 84)
        .background {
            RoundedRectangle(cornerSize: CGSize(width: 22, height: 22))
                .fill(backgroundColor)
        }
        .contextMenu {
            Button("All Versions…", systemImage: "clock.arrow.circlepath") {
                versionsAction(app)
            }
            if !latestIsOlderThanInstalled {
                Button(updateCandidate != nil ? "lc.appBanner.update".loc : "lc.common.install".loc, systemImage: "arrow.down.circle") {
                    installAction(app)
                }
            }
        }
    }
}

private struct LCSourceDownloadProgressButton: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager
    let task: LCDownloadTaskItem

    var body: some View {
        let progress = downloadManager.progressStore.progress(for: task.id)
        Button {
            downloadManager.cancel(task)
        } label: {
            HStack(spacing: 6) {
                ProgressView(value: min(max(progress, 0.05), 1))
                    .progressViewStyle(.circular)
                    .controlSize(.mini)
                Image(systemName: "xmark")
                    .font(.caption.bold())
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
        }
        .buttonStyle(.glass)
    }
}

private final class LCSourceIconCache: @unchecked Sendable {
    static let shared = LCSourceIconCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 250
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()
    private let inFlightLock = OSAllocatedUnfairLock<[String: Task<UIImage?, Never>]>(initialState: [:])

    private init() {}

    func cacheKey(for url: URL, maxPixelSize: Int) -> String {
        "\(url.absoluteString)@\(maxPixelSize)"
    }

    func cachedImage(for url: URL, maxPixelSize: Int) -> UIImage? {
        cache.object(forKey: cacheKey(for: url, maxPixelSize: maxPixelSize) as NSString)
    }

    func loadImage(for url: URL, maxPixelSize: Int) async -> UIImage? {
        let key = cacheKey(for: url, maxPixelSize: maxPixelSize)
        if let existing = cache.object(forKey: key as NSString) {
            return existing
        }

        let task: Task<UIImage?, Never> = inFlightLock.withLock { map in
            if let existingTask = map[key] {
                return existingTask
            }
            let created = Task.detached(priority: .utility) { [weak self] () -> UIImage? in
                defer {
                    self?.inFlightLock.withLock { _ = $0.removeValue(forKey: key) }
                }
                guard let (data, response) = try? await URLSession.shared.data(from: url) else {
                    return nil
                }
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    return nil
                }
                guard let cgImage = Self.downsample(data: data, maxPixelSize: maxPixelSize) else {
                    return nil
                }
                let cost = max(1, cgImage.bytesPerRow * cgImage.height)
                let image = UIImage(cgImage: cgImage)
                self?.cache.setObject(image, forKey: key as NSString, cost: cost)
                return image
            }
            map[key] = created
            return created
        }

        return await task.value
    }

    private static func downsample(data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(16, maxPixelSize)
        ]
        return CGImageSourceCreateThumbnailAtIndex(imageSource, 0, downsampleOptions as CFDictionary)
    }
}

private struct SourceIconView: View {
    let url: URL?
    var pointSize: CGFloat = 60

    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: UIImage?
    @State private var loadedKey: String?

    private var maxPixelSize: Int {
        max(32, Int((pointSize * max(displayScale, 1)).rounded()))
    }

    private var currentKey: String? {
        url.map { LCSourceIconCache.shared.cacheKey(for: $0, maxPixelSize: maxPixelSize) }
    }

    private var displayedImage: UIImage? {
        guard let url, let key = currentKey else { return nil }
        if loadedKey == key, let loadedImage {
            return loadedImage
        }
        return LCSourceIconCache.shared.cachedImage(for: url, maxPixelSize: maxPixelSize)
    }

    var body: some View {
        Group {
            if let image = displayedImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                placeholder
            }
        }
        .task(id: currentKey) {
            guard let url, let key = currentKey else {
                loadedImage = nil
                loadedKey = nil
                return
            }
            if let cached = LCSourceIconCache.shared.cachedImage(for: url, maxPixelSize: maxPixelSize) {
                loadedImage = cached
                loadedKey = key
                return
            }
            let image = await LCSourceIconCache.shared.loadImage(for: url, maxPixelSize: maxPixelSize)
            guard !Task.isCancelled, currentKey == key else { return }
            loadedImage = image
            loadedKey = key
        }
    }

    private var placeholder: some View {
        Image("DefaultIcon")
            .resizable()
            .scaledToFill()
    }
}
