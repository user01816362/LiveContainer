//
//  LCCacheCleaner.swift
//  LiveContainerSwiftUI
//

import Foundation
import WebKit

struct LCCleanSummary: Sendable, Equatable {
    let bytesFreed: Int64
    let itemsRemoved: Int
    let skippedRunningContainers: [String]
    let warnings: [String]

    static let empty = LCCleanSummary(
        bytesFreed: 0,
        itemsRemoved: 0,
        skippedRunningContainers: [],
        warnings: []
    )
}

struct LCDeepCleanOptions: Sendable, Equatable {
    var includeUserManagedAssets: Bool = false
    var includeWebKitSiteData: Bool = false
    var includeStudioModuleCache: Bool = false
    var includeAppIconCaches: Bool = false
    var includeUnusedContainersAndOrphanTemp: Bool = false

    var hasAnySelection: Bool {
        includeUserManagedAssets
            || includeWebKitSiteData
            || includeStudioModuleCache
            || includeAppIconCaches
            || includeUnusedContainersAndOrphanTemp
    }
}

struct LCDeepCleanEstimates: Sendable, Equatable {
    let userManagedAssetsBytes: Int64
    let studioModuleCacheBytes: Int64
    let appIconCachesBytes: Int64
    let unusedContainersCount: Int
    let unusedContainersAndOrphanTempBytes: Int64
    let webKitStoreCount: Int
}

enum LCCacheCleaner {
    private nonisolated static let userManagedAssetsPrefix = "com.apple.UserManagedAssets"
    private nonisolated static let recentExportGraceInterval: TimeInterval = 3600
    private nonisolated static let protectedHostCacheNames: Set<String> = [
        "LCDownloads",
        "StudioModuleCache",
        "LCDebugSessions",
        LCAppStorageSizeStore.cacheFileName,
        "BuiltInSideStoreIconCache"
    ]
    private nonisolated static let recentTempWorkPrefixes: [String] = [
        "LCAppExport-",
        "LCDataExport-",
        "LCBinaryExport-",
        "LCHeaders-",
        "LCInstall-",
        "LCRemoteApp-",
        "LCProjectImport-",
        "LCModuleImport-",
        "LCModuleDL-",
        "LCModuleProbe-",
        "LCModuleWork-",
        "LCTweakImport-",
        "LCTweakDL-",
        "LCTweakProbe-",
        "LCTweakWork-",
        "LCSDK"
    ]

    @MainActor private static var didInitializeWebKit = false

    private nonisolated static var tier1WebKitCacheTypes: Set<String> {
        [
            WKWebsiteDataTypeDiskCache,
            WKWebsiteDataTypeFetchCache,
            WKWebsiteDataTypeMemoryCache
        ]
    }

    private struct ContainerCleanTarget: Sendable {
        let folderName: String
        let displayLabel: String
        let containerURL: URL
        let isExternal: Bool
        let isBuiltInSideStore: Bool
        let stopAccess: @Sendable () -> Void
    }

    private struct AppCleanPlan: Sendable {
        let relativeBundlePath: String
        let bundlePath: String?
        let isBuiltInSideStore: Bool
        let targets: [ContainerCleanTarget]
        let skippedRunning: [String]
        let warnings: [String]
    }

    private struct RawCleanMetrics: Sendable {
        var bytesFreed: Int64 = 0
        var itemsRemoved: Int = 0
        var warnings: [String] = []

        mutating func merge(_ other: RawCleanMetrics) {
            bytesFreed += other.bytesFreed
            itemsRemoved += other.itemsRemoved
            warnings.append(contentsOf: other.warnings)
        }
    }

    // MARK: - Tier 1: Single-App Safe Clean

    @MainActor
    static func cleanApp(_ app: LCAppModel, includeIconCache: Bool = false) async -> LCCleanSummary {
        let plan = buildCleanPlan(for: app, redactAppName: false)
        defer {
            for target in plan.targets {
                target.stopAccess()
            }
        }

        let diskMetrics = await Task.detached(priority: .userInitiated) {
            var metrics = RawCleanMetrics()

            // Remove LiveContainer.tmp from the bundle (never icon PNGs unless includeIconCache == true).
            if !plan.isBuiltInSideStore, let bundlePath = plan.bundlePath, !bundlePath.isEmpty {
                let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
                metrics.merge(Self.removeSingleItemSafely(at: bundleURL.appendingPathComponent("LiveContainer.tmp")))
                if includeIconCache {
                    metrics.merge(Self.removeSingleItemSafely(at: bundleURL.appendingPathComponent("LCAppIconLight.png")))
                    metrics.merge(Self.removeSingleItemSafely(at: bundleURL.appendingPathComponent("LCAppIconDark.png")))
                }
            }

            for target in plan.targets {
                metrics.merge(Self.cleanContainerTier1(
                    target: target,
                    includeIconCache: includeIconCache,
                    includeUserManagedAssets: false
                ))
            }
            return metrics
        }.value

        if includeIconCache {
            app.appInfo.clearIconCache()
        }

        let containerFolderNames = plan.targets.map(\.folderName).filter { !$0.isEmpty }
        await purgeWebKitStores(
            forContainerFolderNames: containerFolderNames,
            dataTypes: tier1WebKitCacheTypes
        )

        for folderName in containerFolderNames {
            LCAppStorageSizeStore.shared.invalidateContainer(folderName: folderName)
        }
        let appCacheKey = plan.relativeBundlePath.isEmpty ? app.bundleIdentifier : plan.relativeBundlePath
        if (includeIconCache || containerFolderNames.isEmpty), !appCacheKey.isEmpty {
            LCAppStorageSizeStore.shared.invalidateApp(
                relativeBundlePath: appCacheKey,
                includeBundle: false
            )
        }

        return LCCleanSummary(
            bytesFreed: diskMetrics.bytesFreed,
            itemsRemoved: diskMetrics.itemsRemoved,
            skippedRunningContainers: plan.skippedRunning,
            warnings: plan.warnings + diskMetrics.warnings
        )
    }

    // MARK: - Tier 1: Global Safe Clean

    @MainActor
    static func cleanAllSafe(sharedModel: SharedModel) async -> LCCleanSummary {
        let apps = collectAllApps(sharedModel: sharedModel)
        let unlockHidden = sharedModel.isHiddenAppUnlocked

        var plans: [AppCleanPlan] = []
        plans.reserveCapacity(apps.count)
        var allKnownContainerFolders = Set<String>()
        var runningContainerFolders = Set<String>()
        var skippedRunning: [String] = []
        var prepWarnings: [String] = []

        for app in apps {
            let redact = app.uiIsHidden && !unlockHidden
            let plan = buildCleanPlan(for: app, redactAppName: redact)
            plans.append(plan)
            skippedRunning.append(contentsOf: plan.skippedRunning)
            prepWarnings.append(contentsOf: plan.warnings)

            for container in app.uiContainers where !container.folderName.isEmpty {
                allKnownContainerFolders.insert(container.folderName)
                if isContainerRunning(container: container, appIsRunning: app.isAppRunning) {
                    runningContainerFolders.insert(container.folderName)
                }
            }
        }

        defer {
            for plan in plans {
                for target in plan.targets {
                    target.stopAccess()
                }
            }
        }

        let capturedPlans = plans
        let knownFolders = allKnownContainerFolders
        let activeFolders = runningContainerFolders

        let diskMetrics = await Task.detached(priority: .userInitiated) {
            var metrics = RawCleanMetrics()

            for plan in capturedPlans {
                if !plan.isBuiltInSideStore, let bundlePath = plan.bundlePath, !bundlePath.isEmpty {
                    let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
                    metrics.merge(Self.removeSingleItemSafely(at: bundleURL.appendingPathComponent("LiveContainer.tmp")))
                }
                for target in plan.targets {
                    metrics.merge(Self.cleanContainerTier1(
                        target: target,
                        includeIconCache: false,
                        includeUserManagedAssets: false
                    ))
                }
            }

            metrics.merge(Self.cleanSharedAppGroupCaches(includeUserManagedAssets: false))
            metrics.merge(Self.cleanHostTempDirectory(
                knownContainerFolders: knownFolders,
                activeContainerFolders: activeFolders
            ))
            metrics.merge(Self.cleanHostCachesDirectory(includeUserManagedAssets: false))

            return metrics
        }.value

        let cleanedFolderNames = plans.flatMap { $0.targets.map(\.folderName) }.filter { !$0.isEmpty }
        await purgeWebKitStores(
            forContainerFolderNames: cleanedFolderNames,
            dataTypes: tier1WebKitCacheTypes
        )

        LCAppStorageSizeStore.shared.invalidateAllData()

        return LCCleanSummary(
            bytesFreed: diskMetrics.bytesFreed,
            itemsRemoved: diskMetrics.itemsRemoved,
            skippedRunningContainers: skippedRunning,
            warnings: prepWarnings + diskMetrics.warnings
        )
    }

    // MARK: - Tier 1 Targeted Host Helpers (for Agent scopes)

    @MainActor
    static func cleanHostTempSafe(sharedModel: SharedModel) async -> LCCleanSummary {
        let apps = collectAllApps(sharedModel: sharedModel)
        var knownFolders = Set<String>()
        var activeFolders = Set<String>()

        for app in apps {
            for container in app.uiContainers where !container.folderName.isEmpty {
                knownFolders.insert(container.folderName)
                if isContainerRunning(container: container, appIsRunning: app.isAppRunning) {
                    activeFolders.insert(container.folderName)
                }
            }
        }

        let known = knownFolders
        let active = activeFolders

        let metrics = await Task.detached(priority: .userInitiated) {
            var result = RawCleanMetrics()
            // Clean children of non-running guest host-tmp directories without unlinking them.
            let hostTmp = FileManager.default.temporaryDirectory
            for folder in known where !active.contains(folder) {
                let guestTmpURL = hostTmp.appendingPathComponent(folder, isDirectory: true)
                result.merge(Self.cleanDirectoryChildrenPreservingInode(at: guestTmpURL))
            }
            result.merge(Self.cleanHostTempDirectory(
                knownContainerFolders: known,
                activeContainerFolders: active
            ))
            return result
        }.value

        LCAppStorageSizeStore.shared.invalidateAllData()

        return LCCleanSummary(
            bytesFreed: metrics.bytesFreed,
            itemsRemoved: metrics.itemsRemoved,
            skippedRunningContainers: Array(activeFolders).sorted(),
            warnings: metrics.warnings
        )
    }

    @MainActor
    static func cleanHostCachesSafe() async -> LCCleanSummary {
        let metrics = await Task.detached(priority: .userInitiated) {
            Self.cleanHostCachesDirectory(includeUserManagedAssets: false)
        }.value

        return LCCleanSummary(
            bytesFreed: metrics.bytesFreed,
            itemsRemoved: metrics.itemsRemoved,
            skippedRunningContainers: [],
            warnings: metrics.warnings
        )
    }

    // MARK: - Tier 2: Opt-in Deep Clean

    @MainActor
    static func cleanDeep(options: LCDeepCleanOptions, sharedModel: SharedModel) async -> LCCleanSummary {
        guard options.hasAnySelection else {
            return .empty
        }

        let apps = collectAllApps(sharedModel: sharedModel)
        let unlockHidden = sharedModel.isHiddenAppUnlocked

        var plans: [AppCleanPlan] = []
        var boundFolderNames = Set<String>()
        var activeFolderNames = Set<String>()
        var skippedRunning: [String] = []
        var prepWarnings: [String] = []

        for app in apps {
            let redact = app.uiIsHidden && !unlockHidden
            let plan = buildCleanPlan(for: app, redactAppName: redact)
            plans.append(plan)
            skippedRunning.append(contentsOf: plan.skippedRunning)
            prepWarnings.append(contentsOf: plan.warnings)

            for container in app.uiContainers where !container.folderName.isEmpty {
                boundFolderNames.insert(container.folderName)
                if isContainerRunning(container: container, appIsRunning: app.isAppRunning) {
                    activeFolderNames.insert(container.folderName)
                }
            }
        }

        defer {
            for plan in plans {
                for target in plan.targets {
                    target.stopAccess()
                }
            }
        }

        // Identify unused containers on @MainActor if requested.
        var unusedFoldersToRemove: [(folderName: String, keychainGroupId: Int, wipeEntireGroup: Bool)] = []
        if options.includeUnusedContainersAndOrphanTemp && sharedModel.multiLCStatus != 2 {
            let candidateFolders = discoverUnusedDataFolders(
                boundFolders: boundFolderNames,
                appDataFolderNames: sharedModel.appDataFolderNames
            )
            let fm = FileManager.default
            for folder in candidateFolders {
                if MultitaskManager.isUsing(container: folder)
                    || LCSharedUtils.getContainerUsingLCScheme(withFolderName: folder) != nil {
                    skippedRunning.append(folder)
                    activeFolderNames.insert(folder)
                    continue
                }
                let infoURL = LCPath.dataPath
                    .appendingPathComponent(folder, isDirectory: true)
                    .appendingPathComponent("LCContainerInfo.plist")
                var keychainGroupId = -1
                if fm.fileExists(atPath: infoURL.path),
                   let infoDict = NSDictionary(contentsOf: infoURL) as? [String: Any],
                   let groupNumber = infoDict["keychainGroupId"] as? NSNumber {
                    keychainGroupId = groupNumber.intValue
                }
                let wipeEntire = keychainGroupId > 0
                    && LCContainer.isKeychainGroupIdUnique(keychainGroupId, forFolderName: folder)
                unusedFoldersToRemove.append((folder, keychainGroupId, wipeEntire))
            }
        }

        let capturedPlans = plans
        let capturedUnused = unusedFoldersToRemove
        let capturedBound = boundFolderNames
        let capturedActive = activeFolderNames

        let diskResult: (metrics: RawCleanMetrics, removedUnusedFolders: [String]) = await Task.detached(priority: .userInitiated) {
            var metrics = RawCleanMetrics()
            var removedUnused: [String] = []
            let fm = FileManager.default

            if options.includeUserManagedAssets {
                for plan in capturedPlans {
                    for target in plan.targets {
                        metrics.merge(Self.cleanUserManagedAssets(in: target.containerURL.appendingPathComponent("Library/Caches", isDirectory: true)))
                        let isolatedGroups = target.containerURL.appendingPathComponent("LCAppGroup", isDirectory: true)
                        if let children = try? fm.contentsOfDirectory(at: isolatedGroups, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
                            for groupDir in children {
                                metrics.merge(Self.cleanUserManagedAssets(in: groupDir.appendingPathComponent("Library/Caches", isDirectory: true)))
                            }
                        }
                    }
                }
                for root in Self.uniquePaths([LCPath.appGroupPath, LCPath.lcGroupAppGroupPath]) {
                    if let groups = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: []) {
                        for groupDir in groups {
                            metrics.merge(Self.cleanUserManagedAssets(in: groupDir.appendingPathComponent("Library/Caches", isDirectory: true)))
                        }
                    }
                }
                if let hostCaches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
                    metrics.merge(Self.cleanUserManagedAssets(in: hostCaches))
                }
            }

            if options.includeStudioModuleCache {
                metrics.merge(Self.cleanDirectoryChildrenPreservingInode(at: LCPath.studioModuleCachePath))
            }

            if options.includeAppIconCaches {
                for plan in capturedPlans {
                    if plan.isBuiltInSideStore {
                        let sideStoreIcons = LCPath.docPath
                            .appendingPathComponent("SideStore/Library/Caches/BuiltInSideStoreIconCache", isDirectory: true)
                        metrics.merge(Self.cleanDirectoryChildrenPreservingInode(at: sideStoreIcons))
                    } else if let bundlePath = plan.bundlePath, !bundlePath.isEmpty {
                        let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
                        metrics.merge(Self.removeSingleItemSafely(at: bundleURL.appendingPathComponent("LCAppIconLight.png")))
                        metrics.merge(Self.removeSingleItemSafely(at: bundleURL.appendingPathComponent("LCAppIconDark.png")))
                    }
                }
            }

            if options.includeUnusedContainersAndOrphanTemp {
                for item in capturedUnused {
                    let folderURL = LCPath.dataPath.appendingPathComponent(item.folderName, isDirectory: true)
                    let sizeBefore = LCAppStorageSizeStore.calculateAllocatedSize(at: folderURL) ?? 0
                    do {
                        if fm.fileExists(atPath: folderURL.path) {
                            try fm.removeItem(at: folderURL)
                            metrics.bytesFreed += sizeBefore
                            metrics.itemsRemoved += 1
                        }
                        removedUnused.append(item.folderName)
                    } catch {
                        if !LCAppStorageSizeStore.isNoSuchFileError(error) {
                            metrics.warnings.append("Could not remove unused container \(item.folderName): \(error.localizedDescription)")
                        }
                    }

                    let tmpSubdir = fm.temporaryDirectory.appendingPathComponent(item.folderName, isDirectory: true)
                    if fm.fileExists(atPath: tmpSubdir.path) {
                        metrics.merge(Self.removeSingleItemSafely(at: tmpSubdir))
                    }
                }

                // Remove orphan UUID-named folders and stale exports in tmp/.
                let hostTmp = fm.temporaryDirectory
                let now = Date()
                if let entries = try? fm.contentsOfDirectory(at: hostTmp, includingPropertiesForKeys: nil, options: []) {
                    for entry in entries {
                        let name = entry.lastPathComponent
                        if capturedBound.contains(name) || capturedActive.contains(name) {
                            continue
                        }
                        if name == "LCStaging" {
                            let stagingDir = LCPackageStagingManager.stagingBaseDirectoryURL(fileManager: fm)
                            let beforeBytes = LCAppStorageSizeStore.calculateAllocatedSize(at: stagingDir) ?? 0
                            LCPackageStagingManager.cleanupStaleStagingDirectories(fileManager: fm)
                            let afterBytes = LCAppStorageSizeStore.calculateAllocatedSize(at: stagingDir) ?? 0
                            if beforeBytes > afterBytes {
                                metrics.bytesFreed += (beforeBytes - afterBytes)
                                metrics.itemsRemoved += 1
                            }
                            continue
                        }
                        if name == "LCModuleStaging" || name == "LCTweakStaging" {
                            // Apply 1-hour grace period so active imports/downloads are never wiped mid-flight.
                            metrics.merge(Self.cleanExpiredDirectoryChildren(
                                at: entry,
                                olderThan: Self.recentExportGraceInterval,
                                now: now
                            ))
                            continue
                        }
                        if name == "LCExports" {
                            metrics.merge(Self.cleanDirectoryChildrenPreservingInode(at: entry))
                            continue
                        }
                        if UUID(uuidString: name) != nil || Self.recentTempWorkPrefixes.contains(where: { name.hasPrefix($0) }) {
                            metrics.merge(Self.removeSingleItemSafely(at: entry))
                        }
                    }
                }
            }

            return (metrics, removedUnused)
        }.value

        if options.includeAppIconCaches {
            for app in apps {
                app.appInfo.clearIconCache()
            }
        }

        if options.includeUnusedContainersAndOrphanTemp && !diskResult.removedUnusedFolders.isEmpty {
            let removedSet = Set(diskResult.removedUnusedFolders)
            for item in unusedFoldersToRemove where removedSet.contains(item.folderName) {
                LCUtils.removeAppKeychain(
                    dataUUID: item.folderName,
                    keychainGroupId: item.keychainGroupId,
                    wipeEntireGroup: item.wipeEntireGroup
                )
                LCSharedUtils.removeWebKitDataStore(forContainerUUID: item.folderName)
            }
            sharedModel.appDataFolderNames.removeAll { removedSet.contains($0) }
        }

        var webKitItemsCleared = 0
        if options.includeWebKitSiteData {
            let targetFolders = plans.flatMap { $0.targets.map(\.folderName) }.filter { !$0.isEmpty }
            webKitItemsCleared = await purgeWebKitStores(
                forContainerFolderNames: targetFolders,
                dataTypes: WKWebsiteDataStore.allWebsiteDataTypes()
            )
        }

        LCAppStorageSizeStore.shared.invalidateAllData()

        return LCCleanSummary(
            bytesFreed: diskResult.metrics.bytesFreed,
            itemsRemoved: diskResult.metrics.itemsRemoved + webKitItemsCleared,
            skippedRunningContainers: skippedRunning,
            warnings: prepWarnings + diskResult.metrics.warnings
        )
    }

    // MARK: - Off-Main Reclaimable Estimators

    @MainActor
    static func estimateReclaimableBytes(for app: LCAppModel) async -> Int64 {
        let plan = buildCleanPlan(for: app, redactAppName: false)
        defer {
            for target in plan.targets {
                target.stopAccess()
            }
        }

        return await Task.detached(priority: .utility) {
            var total: Int64 = 0
            if !plan.isBuiltInSideStore, let bundlePath = plan.bundlePath, !bundlePath.isEmpty {
                let tmpFile = URL(fileURLWithPath: bundlePath, isDirectory: true)
                    .appendingPathComponent("LiveContainer.tmp")
                total += LCAppStorageSizeStore.calculateAllocatedSize(at: tmpFile) ?? 0
            }
            for target in plan.targets {
                total += Self.estimateContainerTier1Bytes(target: target)
            }
            return total
        }.value
    }

    @MainActor
    static func estimateGlobalReclaimableBytes(sharedModel: SharedModel) async -> Int64 {
        let apps = collectAllApps(sharedModel: sharedModel)

        var plans: [AppCleanPlan] = []
        plans.reserveCapacity(apps.count)
        var allKnownFolders = Set<String>()
        var activeFolders = Set<String>()

        for app in apps {
            plans.append(buildCleanPlan(for: app, redactAppName: true))
            for container in app.uiContainers where !container.folderName.isEmpty {
                allKnownFolders.insert(container.folderName)
                if isContainerRunning(container: container, appIsRunning: app.isAppRunning) {
                    activeFolders.insert(container.folderName)
                }
            }
        }

        defer {
            for plan in plans {
                for target in plan.targets {
                    target.stopAccess()
                }
            }
        }

        let capturedPlans = plans
        let known = allKnownFolders
        let active = activeFolders

        return await Task.detached(priority: .utility) {
            var total: Int64 = 0

            for plan in capturedPlans {
                if !plan.isBuiltInSideStore, let bundlePath = plan.bundlePath, !bundlePath.isEmpty {
                    let tmpFile = URL(fileURLWithPath: bundlePath, isDirectory: true)
                        .appendingPathComponent("LiveContainer.tmp")
                    total += LCAppStorageSizeStore.calculateAllocatedSize(at: tmpFile) ?? 0
                }
                for target in plan.targets {
                    total += Self.estimateContainerTier1Bytes(target: target)
                }
            }

            total += Self.estimateSharedAppGroupCachesBytes()
            total += Self.estimateHostTempSafeBytes(knownContainerFolders: known, activeContainerFolders: active)
            total += Self.estimateHostCachesSafeBytes()
            return total
        }.value
    }

    @MainActor
    static func estimateDeepCleanBytes(sharedModel: SharedModel) async -> LCDeepCleanEstimates {
        let apps = collectAllApps(sharedModel: sharedModel)

        var plans: [AppCleanPlan] = []
        var boundFolders = Set<String>()
        var activeFolders = Set<String>()

        for app in apps {
            plans.append(buildCleanPlan(for: app, redactAppName: true))
            for container in app.uiContainers where !container.folderName.isEmpty {
                boundFolders.insert(container.folderName)
                if isContainerRunning(container: container, appIsRunning: app.isAppRunning) {
                    activeFolders.insert(container.folderName)
                }
            }
        }

        defer {
            for plan in plans {
                for target in plan.targets {
                    target.stopAccess()
                }
            }
        }

        let unusedFolders: [String]
        if sharedModel.multiLCStatus != 2 {
            unusedFolders = discoverUnusedDataFolders(
                boundFolders: boundFolders,
                appDataFolderNames: sharedModel.appDataFolderNames
            ).filter { folder in
                !MultitaskManager.isUsing(container: folder)
                    && LCSharedUtils.getContainerUsingLCScheme(withFolderName: folder) == nil
            }
        } else {
            unusedFolders = []
        }

        let targetFolders = plans.flatMap { $0.targets.map(\.folderName) }.filter { !$0.isEmpty }
        let webKitCount = await countExistingWebKitStores(forContainerFolderNames: targetFolders)

        let capturedPlans = plans
        let capturedUnused = unusedFolders
        let capturedBound = boundFolders
        let capturedActive = activeFolders

        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            var userManagedBytes: Int64 = 0
            var iconCacheBytes: Int64 = 0

            for plan in capturedPlans {
                if plan.isBuiltInSideStore {
                    let sideStoreIcons = LCPath.docPath
                        .appendingPathComponent("SideStore/Library/Caches/BuiltInSideStoreIconCache", isDirectory: true)
                    iconCacheBytes += LCAppStorageSizeStore.calculateAllocatedSize(at: sideStoreIcons) ?? 0
                } else if let bundlePath = plan.bundlePath, !bundlePath.isEmpty {
                    let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
                    iconCacheBytes += LCAppStorageSizeStore.calculateAllocatedSize(at: bundleURL.appendingPathComponent("LCAppIconLight.png")) ?? 0
                    iconCacheBytes += LCAppStorageSizeStore.calculateAllocatedSize(at: bundleURL.appendingPathComponent("LCAppIconDark.png")) ?? 0
                }

                for target in plan.targets {
                    userManagedBytes += Self.estimateUserManagedAssetsBytes(in: target.containerURL.appendingPathComponent("Library/Caches", isDirectory: true))
                    let isolatedGroups = target.containerURL.appendingPathComponent("LCAppGroup", isDirectory: true)
                    if let children = try? fm.contentsOfDirectory(at: isolatedGroups, includingPropertiesForKeys: nil, options: []) {
                        for groupDir in children {
                            userManagedBytes += Self.estimateUserManagedAssetsBytes(in: groupDir.appendingPathComponent("Library/Caches", isDirectory: true))
                        }
                    }
                }
            }

            for root in Self.uniquePaths([LCPath.appGroupPath, LCPath.lcGroupAppGroupPath]) {
                if let groups = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) {
                    for groupDir in groups {
                        userManagedBytes += Self.estimateUserManagedAssetsBytes(in: groupDir.appendingPathComponent("Library/Caches", isDirectory: true))
                    }
                }
            }
            if let hostCaches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
                userManagedBytes += Self.estimateUserManagedAssetsBytes(in: hostCaches)
            }

            let studioBytes = LCAppStorageSizeStore.calculateAllocatedSize(at: LCPath.studioModuleCachePath) ?? 0

            var unusedAndOrphanBytes: Int64 = 0
            for folder in capturedUnused {
                let folderURL = LCPath.dataPath.appendingPathComponent(folder, isDirectory: true)
                unusedAndOrphanBytes += LCAppStorageSizeStore.calculateAllocatedSize(at: folderURL) ?? 0
                let tmpSubdir = fm.temporaryDirectory.appendingPathComponent(folder, isDirectory: true)
                unusedAndOrphanBytes += LCAppStorageSizeStore.calculateAllocatedSize(at: tmpSubdir) ?? 0
            }

            let hostTmp = fm.temporaryDirectory
            let now = Date()
            if let entries = try? fm.contentsOfDirectory(at: hostTmp, includingPropertiesForKeys: nil, options: []) {
                for entry in entries {
                    let name = entry.lastPathComponent
                    if capturedBound.contains(name) || capturedActive.contains(name) || capturedUnused.contains(name) {
                        continue
                    }
                    if name == "LCModuleStaging" || name == "LCTweakStaging" {
                        unusedAndOrphanBytes += Self.estimateExpiredChildrenBytes(
                            at: entry,
                            olderThan: Self.recentExportGraceInterval,
                            now: now
                        )
                    } else if name == "LCExports"
                        || UUID(uuidString: name) != nil
                        || Self.recentTempWorkPrefixes.contains(where: { name.hasPrefix($0) }) {
                        unusedAndOrphanBytes += LCAppStorageSizeStore.calculateAllocatedSize(at: entry) ?? 0
                    }
                }
            }

            return LCDeepCleanEstimates(
                userManagedAssetsBytes: userManagedBytes,
                studioModuleCacheBytes: studioBytes,
                appIconCachesBytes: iconCacheBytes,
                unusedContainersCount: capturedUnused.count,
                unusedContainersAndOrphanTempBytes: unusedAndOrphanBytes,
                webKitStoreCount: webKitCount
            )
        }.value
    }

    // MARK: - MainActor Plan & WebKit Helpers

    @MainActor
    private static func collectAllApps(sharedModel: SharedModel) -> [LCAppModel] {
        var seen = Set<ObjectIdentifier>()
        var result: [LCAppModel] = []
        for app in sharedModel.apps + sharedModel.hiddenApps {
            if seen.insert(ObjectIdentifier(app)).inserted {
                result.append(app)
            }
        }
        if UserDefaults.sideStoreExist() {
            let sideStore = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared)
            result.append(sideStore)
        }
        return result
    }

    @MainActor
    private static func isContainerRunning(container: LCContainer, appIsRunning: Bool) -> Bool {
        if appIsRunning {
            return true
        }
        guard !container.folderName.isEmpty else {
            return false
        }
        if MultitaskManager.isUsing(container: container.folderName) {
            return true
        }
        if LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil {
            return true
        }
        return false
    }

    @MainActor
    private static func buildCleanPlan(for app: LCAppModel, redactAppName: Bool) -> AppCleanPlan {
        let isBuiltIn = app.appInfo is BuiltInSideStoreAppInfo
        let appLabel = redactAppName ? "Hidden App" : app.displayName
        let relPath = app.appInfo.relativeBundlePath ?? ""

        var targets: [ContainerCleanTarget] = []
        var skippedRunning: [String] = []
        var warnings: [String] = []

        for container in app.uiContainers {
            let containerLabel: String
            if redactAppName {
                containerLabel = appLabel
            } else if container.name.isEmpty || container.name == container.folderName {
                containerLabel = "\(appLabel) [\(container.folderName)]"
            } else {
                containerLabel = "\(appLabel) (\(container.name))"
            }

            if isContainerRunning(container: container, appIsRunning: app.isAppRunning) {
                skippedRunning.append(containerLabel)
                continue
            }

            if container.storageBookMark != nil {
                do {
                    let access = try LCAgentLiveContainerTools.resolveAccessibleContainerURL(container)
                    targets.append(ContainerCleanTarget(
                        folderName: container.folderName,
                        displayLabel: containerLabel,
                        containerURL: access.url,
                        isExternal: true,
                        isBuiltInSideStore: isBuiltIn,
                        stopAccess: access.stopAccess
                    ))
                } catch {
                    warnings.append("Skipped unreachable external container '\(containerLabel)': \(error.localizedDescription)")
                }
            } else {
                targets.append(ContainerCleanTarget(
                    folderName: container.folderName,
                    displayLabel: containerLabel,
                    containerURL: container.containerURL,
                    isExternal: false,
                    isBuiltInSideStore: isBuiltIn,
                    stopAccess: {}
                ))
            }
        }

        return AppCleanPlan(
            relativeBundlePath: relPath,
            bundlePath: app.appInfo.bundlePath(),
            isBuiltInSideStore: isBuiltIn,
            targets: targets,
            skippedRunning: skippedRunning,
            warnings: warnings
        )
    }

    @MainActor
    private static func discoverUnusedDataFolders(
        boundFolders: Set<String>,
        appDataFolderNames: [String]
    ) -> [String] {
        var candidates = Set(appDataFolderNames)
        if let onDisk = try? FileManager.default.contentsOfDirectory(atPath: LCPath.dataPath.path) {
            candidates.formUnion(onDisk)
        }
        return candidates
            .filter { !$0.isEmpty && !$0.hasPrefix(".") && !boundFolders.contains($0) }
            .sorted()
    }

    @MainActor
    private static func ensureWebKitInitializedIfPresent() -> Bool {
        let webKitDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/WebKit")
        guard FileManager.default.fileExists(atPath: webKitDir) else {
            return false
        }
        if !didInitializeWebKit {
            didInitializeWebKit = true
            _ = WKWebsiteDataStore.default()
            _ = WKWebViewConfiguration()
        }
        return true
    }

    @MainActor
    private static func matchingWebKitStoreUUIDs(forContainerFolderNames folderNames: [String]) async -> [UUID] {
        guard !folderNames.isEmpty, ensureWebKitInitializedIfPresent() else {
            return []
        }
        let existingIDs = Set(await WKWebsiteDataStore.allDataStoreIdentifiers)
        guard !existingIDs.isEmpty else {
            return []
        }

        var matched: [UUID] = []
        var seen = Set<UUID>()
        for folder in folderNames {
            let candidateUUID = UUID(uuidString: folder)
                ?? LCSharedUtils.webKitStoreIdentifier(forContainerUUID: folder)
            if let uuid = candidateUUID, existingIDs.contains(uuid), seen.insert(uuid).inserted {
                matched.append(uuid)
            }
        }
        return matched
    }

    @MainActor
    @discardableResult
    private static func purgeWebKitStores(
        forContainerFolderNames folderNames: [String],
        dataTypes: Set<String>
    ) async -> Int {
        let storeUUIDs = await matchingWebKitStoreUUIDs(forContainerFolderNames: folderNames)
        guard !storeUUIDs.isEmpty else { return 0 }

        for uuid in storeUUIDs {
            let store = WKWebsiteDataStore(forIdentifier: uuid)
            await store.removeData(ofTypes: dataTypes, modifiedSince: .distantPast)
        }
        return storeUUIDs.count
    }

    @MainActor
    private static func countExistingWebKitStores(forContainerFolderNames folderNames: [String]) async -> Int {
        await matchingWebKitStoreUUIDs(forContainerFolderNames: folderNames).count
    }

    // MARK: - Off-Main Filesystem Cleanup Helpers

    private nonisolated static func cleanContainerTier1(
        target: ContainerCleanTarget,
        includeIconCache: Bool,
        includeUserManagedAssets: Bool
    ) -> RawCleanMetrics {
        let fm = FileManager.default
        var metrics = RawCleanMetrics()

        // 1. Clean real host-tmp subdirectory `<host_TMPDIR>/<folderName>` (preserving directory inode).
        if !target.folderName.isEmpty {
            let hostGuestTmp = fm.temporaryDirectory.appendingPathComponent(target.folderName, isDirectory: true)
            metrics.merge(cleanDirectoryChildrenPreservingInode(at: hostGuestTmp))
        }

        // 2. `<container>/tmp`: NEVER unlink if it is a symlink; clean children only if it is a real directory.
        let containerTmp = target.containerURL.appendingPathComponent("tmp", isDirectory: true)
        if !isSymbolicLink(at: containerTmp) {
            metrics.merge(cleanDirectoryChildrenPreservingInode(at: containerTmp))
        }

        // 3. `<container>/Library/Caches`: preserve directory inode, skip `com.apple.UserManagedAssets*` and icon cache.
        let cachesURL = target.containerURL.appendingPathComponent("Library/Caches", isDirectory: true)
        var skipCacheNames = Set<String>()
        if !includeIconCache {
            skipCacheNames.insert("BuiltInSideStoreIconCache")
        }
        metrics.merge(cleanDirectoryChildrenPreservingInode(
            at: cachesURL,
            skipExactNames: skipCacheNames,
            skipPrefixes: includeUserManagedAssets ? [] : [userManagedAssetsPrefix]
        ))

        // 4. `<container>/Library/SplashBoard/Snapshots` & `<container>/Library/Saved Application State`.
        metrics.merge(cleanDirectoryChildrenPreservingInode(
            at: target.containerURL.appendingPathComponent("Library/SplashBoard/Snapshots", isDirectory: true)
        ))
        metrics.merge(cleanDirectoryChildrenPreservingInode(
            at: target.containerURL.appendingPathComponent("Library/Saved Application State", isDirectory: true)
        ))

        // 5. Isolated `<container>/LCAppGroup/*/Library/Caches`.
        let isolatedAppGroups = target.containerURL.appendingPathComponent("LCAppGroup", isDirectory: true)
        if !isSymbolicLink(at: isolatedAppGroups),
           let groupDirs = try? fm.contentsOfDirectory(
            at: isolatedAppGroups,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
           ) {
            for groupDir in groupDirs {
                let groupCaches = groupDir.appendingPathComponent("Library/Caches", isDirectory: true)
                metrics.merge(cleanDirectoryChildrenPreservingInode(
                    at: groupCaches,
                    skipPrefixes: includeUserManagedAssets ? [] : [userManagedAssetsPrefix]
                ))
            }
        }

        return metrics
    }

    private nonisolated static func cleanSharedAppGroupCaches(includeUserManagedAssets: Bool) -> RawCleanMetrics {
        let fm = FileManager.default
        var metrics = RawCleanMetrics()

        for root in uniquePaths([LCPath.appGroupPath, LCPath.lcGroupAppGroupPath]) {
            guard !isSymbolicLink(at: root),
                  let groupDirs = try? fm.contentsOfDirectory(
                    at: root,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: []
                  ) else {
                continue
            }
            for groupDir in groupDirs {
                let groupCaches = groupDir.appendingPathComponent("Library/Caches", isDirectory: true)
                metrics.merge(cleanDirectoryChildrenPreservingInode(
                    at: groupCaches,
                    skipPrefixes: includeUserManagedAssets ? [] : [userManagedAssetsPrefix]
                ))
            }
        }
        return metrics
    }

    private nonisolated static func cleanHostTempDirectory(
        knownContainerFolders: Set<String>,
        activeContainerFolders: Set<String>
    ) -> RawCleanMetrics {
        let fm = FileManager.default
        let hostTmp = fm.temporaryDirectory
        var metrics = RawCleanMetrics()

        // Clean stale LCPackageStagingManager sessions while preserving active sessions.
        let stagingDir = LCPackageStagingManager.stagingBaseDirectoryURL(fileManager: fm)
        let beforeStagingBytes = LCAppStorageSizeStore.calculateAllocatedSize(at: stagingDir) ?? 0
        let beforeStagingCount = ((try? fm.contentsOfDirectory(atPath: stagingDir.path)) ?? []).count
        LCPackageStagingManager.cleanupStaleStagingDirectories(fileManager: fm)
        let afterStagingBytes = LCAppStorageSizeStore.calculateAllocatedSize(at: stagingDir) ?? 0
        let afterStagingCount = ((try? fm.contentsOfDirectory(atPath: stagingDir.path)) ?? []).count
        if beforeStagingBytes > afterStagingBytes || beforeStagingCount > afterStagingCount {
            metrics.bytesFreed += max(0, beforeStagingBytes - afterStagingBytes)
            metrics.itemsRemoved += max(0, beforeStagingCount - afterStagingCount)
        }

        guard let entries = try? fm.contentsOfDirectory(
            at: hostTmp,
            includingPropertiesForKeys: [.contentModificationDateKey, .isSymbolicLinkKey],
            options: []
        ) else {
            return metrics
        }

        let now = Date()
        for entry in entries {
            let name = entry.lastPathComponent

            // Always preserve active guest host-tmp directories AND known container tmp directory inodes
            // (non-running container tmp children were already cleaned above).
            if activeContainerFolders.contains(name) || knownContainerFolders.contains(name) {
                continue
            }
            // Staging directory handled via LCPackageStagingManager above.
            if name == stagingDir.lastPathComponent {
                continue
            }
            // Preserve guest Inbox symlinks created by LCBootstrap.
            if name.hasSuffix("-Inbox") && isSymbolicLink(at: entry) {
                continue
            }

            // Inside LCExports / LCModuleStaging / LCTweakStaging, remove only expired items (>= 1 hour old).
            if name == "LCExports" || name == "LCModuleStaging" || name == "LCTweakStaging" {
                metrics.merge(cleanExpiredDirectoryChildren(at: entry, olderThan: recentExportGraceInterval, now: now))
                continue
            }

            // Preserve recent export / staging temp dirs or export files (< 1 hour old).
            if isRecentExportOrTempItem(entry, name: name, now: now) {
                continue
            }

            metrics.merge(removeSingleItemSafely(at: entry))
        }

        return metrics
    }

    private nonisolated static func cleanHostCachesDirectory(includeUserManagedAssets: Bool) -> RawCleanMetrics {
        let fm = FileManager.default
        var metrics = RawCleanMetrics()

        // Clean orphaned `.download` files in LCDownloads while preserving active/paused downloads and tasks.json.
        if let cachesDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let downloadsDir = cachesDir.appendingPathComponent("LCDownloads", isDirectory: true)
            let beforeDownloadsBytes = LCAppStorageSizeStore.calculateAllocatedSize(at: downloadsDir) ?? 0
            let beforeDownloadsCount = ((try? fm.contentsOfDirectory(atPath: downloadsDir.path)) ?? []).count
            LCDownloadManager.cleanupOrphanedDownloads(fileManager: fm)
            let afterDownloadsBytes = LCAppStorageSizeStore.calculateAllocatedSize(at: downloadsDir) ?? 0
            let afterDownloadsCount = ((try? fm.contentsOfDirectory(atPath: downloadsDir.path)) ?? []).count
            if beforeDownloadsBytes > afterDownloadsBytes || beforeDownloadsCount > afterDownloadsCount {
                metrics.bytesFreed += max(0, beforeDownloadsBytes - afterDownloadsBytes)
                metrics.itemsRemoved += max(0, beforeDownloadsCount - afterDownloadsCount)
            }

            metrics.merge(cleanDirectoryChildrenPreservingInode(
                at: cachesDir,
                skipExactNames: protectedHostCacheNames,
                skipPrefixes: includeUserManagedAssets ? [] : [userManagedAssetsPrefix]
            ))
        }

        return metrics
    }

    private nonisolated static func cleanUserManagedAssets(in cachesURL: URL) -> RawCleanMetrics {
        let fm = FileManager.default
        guard !isSymbolicLink(at: cachesURL),
              let entries = try? fm.contentsOfDirectory(at: cachesURL, includingPropertiesForKeys: nil, options: []) else {
            return RawCleanMetrics()
        }
        var metrics = RawCleanMetrics()
        for entry in entries where entry.lastPathComponent.hasPrefix(userManagedAssetsPrefix) {
            metrics.merge(removeSingleItemSafely(at: entry))
        }
        return metrics
    }

    private nonisolated static func cleanDirectoryChildrenPreservingInode(
        at directoryURL: URL,
        skipExactNames: Set<String> = [],
        skipPrefixes: [String] = []
    ) -> RawCleanMetrics {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard !isSymbolicLink(at: directoryURL),
              fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir),
              isDir.boolValue else {
            return RawCleanMetrics()
        }

        let entries: [URL]
        do {
            entries = try fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil, options: [])
        } catch {
            if LCAppStorageSizeStore.isNoSuchFileError(error) {
                return RawCleanMetrics()
            }
            return RawCleanMetrics(
                bytesFreed: 0,
                itemsRemoved: 0,
                warnings: ["Could not inspect \(directoryURL.lastPathComponent): \(error.localizedDescription)"]
            )
        }

        var metrics = RawCleanMetrics()
        for entry in entries {
            let name = entry.lastPathComponent
            if skipExactNames.contains(name) {
                continue
            }
            if skipPrefixes.contains(where: { name.hasPrefix($0) }) {
                continue
            }
            metrics.merge(removeSingleItemSafely(at: entry))
        }
        return metrics
    }

    private nonisolated static func cleanExpiredDirectoryChildren(
        at directoryURL: URL,
        olderThan graceInterval: TimeInterval,
        now: Date
    ) -> RawCleanMetrics {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard !isSymbolicLink(at: directoryURL),
              fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir),
              isDir.boolValue,
              let entries = try? fm.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: []
              ) else {
            return RawCleanMetrics()
        }

        var metrics = RawCleanMetrics()
        for entry in entries {
            guard let modDate = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now.timeIntervalSince(modDate) > graceInterval else {
                continue
            }
            metrics.merge(removeSingleItemSafely(at: entry))
        }
        return metrics
    }

    private nonisolated static func removeSingleItemSafely(at url: URL) -> RawCleanMetrics {
        let fm = FileManager.default
        let isLink = isSymbolicLink(at: url)
        guard isLink || fm.fileExists(atPath: url.path) else {
            return RawCleanMetrics()
        }

        let itemSize: Int64 = isLink ? 0 : (LCAppStorageSizeStore.calculateAllocatedSize(at: url) ?? 0)
        do {
            try fm.removeItem(at: url)
            return RawCleanMetrics(bytesFreed: itemSize, itemsRemoved: 1, warnings: [])
        } catch {
            if LCAppStorageSizeStore.isNoSuchFileError(error) {
                return RawCleanMetrics()
            }
            return RawCleanMetrics(
                bytesFreed: 0,
                itemsRemoved: 0,
                warnings: ["Could not remove \(url.lastPathComponent): \(error.localizedDescription)"]
            )
        }
    }

    // MARK: - Off-Main Estimation Helpers

    private nonisolated static func estimateContainerTier1Bytes(target: ContainerCleanTarget) -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0

        if !target.folderName.isEmpty {
            let hostGuestTmp = fm.temporaryDirectory.appendingPathComponent(target.folderName, isDirectory: true)
            total += LCAppStorageSizeStore.calculateAllocatedSize(at: hostGuestTmp) ?? 0
        }

        let containerTmp = target.containerURL.appendingPathComponent("tmp", isDirectory: true)
        if !isSymbolicLink(at: containerTmp) {
            total += LCAppStorageSizeStore.calculateAllocatedSize(at: containerTmp) ?? 0
        }

        total += estimateDirectoryChildrenBytes(
            at: target.containerURL.appendingPathComponent("Library/Caches", isDirectory: true),
            skipExactNames: ["BuiltInSideStoreIconCache"],
            skipPrefixes: [userManagedAssetsPrefix]
        )

        total += LCAppStorageSizeStore.calculateAllocatedSize(
            at: target.containerURL.appendingPathComponent("Library/SplashBoard/Snapshots", isDirectory: true)
        ) ?? 0

        total += LCAppStorageSizeStore.calculateAllocatedSize(
            at: target.containerURL.appendingPathComponent("Library/Saved Application State", isDirectory: true)
        ) ?? 0

        let isolatedGroups = target.containerURL.appendingPathComponent("LCAppGroup", isDirectory: true)
        if !isSymbolicLink(at: isolatedGroups),
           let groupDirs = try? fm.contentsOfDirectory(at: isolatedGroups, includingPropertiesForKeys: nil, options: []) {
            for groupDir in groupDirs {
                total += estimateDirectoryChildrenBytes(
                    at: groupDir.appendingPathComponent("Library/Caches", isDirectory: true),
                    skipExactNames: [],
                    skipPrefixes: [userManagedAssetsPrefix]
                )
            }
        }

        return total
    }

    private nonisolated static func estimateSharedAppGroupCachesBytes() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for root in uniquePaths([LCPath.appGroupPath, LCPath.lcGroupAppGroupPath]) {
            guard !isSymbolicLink(at: root),
                  let groupDirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: []) else {
                continue
            }
            for groupDir in groupDirs {
                total += estimateDirectoryChildrenBytes(
                    at: groupDir.appendingPathComponent("Library/Caches", isDirectory: true),
                    skipExactNames: [],
                    skipPrefixes: [userManagedAssetsPrefix]
                )
            }
        }
        return total
    }

    private nonisolated static func estimateHostTempSafeBytes(
        knownContainerFolders: Set<String>,
        activeContainerFolders: Set<String>
    ) -> Int64 {
        let fm = FileManager.default
        let hostTmp = fm.temporaryDirectory
        let stagingDirName = LCPackageStagingManager.stagingBaseDirectoryURL(fileManager: fm).lastPathComponent
        guard let entries = try? fm.contentsOfDirectory(
            at: hostTmp,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []
        ) else {
            return 0
        }

        let now = Date()
        var total: Int64 = 0

        for entry in entries {
            let name = entry.lastPathComponent
            if activeContainerFolders.contains(name) || knownContainerFolders.contains(name) {
                continue
            }
            if name == stagingDirName {
                // Only count stale staging sessions (conservative: skip active or recent < 1h).
                total += estimateExpiredChildrenBytes(at: entry, olderThan: recentExportGraceInterval, now: now)
                continue
            }
            if name.hasSuffix("-Inbox") && isSymbolicLink(at: entry) {
                continue
            }
            if name == "LCExports" || name == "LCModuleStaging" || name == "LCTweakStaging" {
                total += estimateExpiredChildrenBytes(at: entry, olderThan: recentExportGraceInterval, now: now)
                continue
            }
            if isRecentExportOrTempItem(entry, name: name, now: now) {
                continue
            }
            total += LCAppStorageSizeStore.calculateAllocatedSize(at: entry) ?? 0
        }
        return total
    }

    private nonisolated static func estimateHostCachesSafeBytes() -> Int64 {
        let fm = FileManager.default
        guard let cachesDir = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return 0
        }
        return estimateDirectoryChildrenBytes(
            at: cachesDir,
            skipExactNames: protectedHostCacheNames,
            skipPrefixes: [userManagedAssetsPrefix]
        )
    }

    private nonisolated static func estimateUserManagedAssetsBytes(in cachesURL: URL) -> Int64 {
        let fm = FileManager.default
        guard !isSymbolicLink(at: cachesURL),
              let entries = try? fm.contentsOfDirectory(at: cachesURL, includingPropertiesForKeys: nil, options: []) else {
            return 0
        }
        var total: Int64 = 0
        for entry in entries where entry.lastPathComponent.hasPrefix(userManagedAssetsPrefix) {
            total += LCAppStorageSizeStore.calculateAllocatedSize(at: entry) ?? 0
        }
        return total
    }

    private nonisolated static func estimateDirectoryChildrenBytes(
        at directoryURL: URL,
        skipExactNames: Set<String>,
        skipPrefixes: [String]
    ) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard !isSymbolicLink(at: directoryURL),
              fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir),
              isDir.boolValue,
              let entries = try? fm.contentsOfDirectory(at: directoryURL, includingPropertiesForKeys: nil, options: []) else {
            return 0
        }

        var total: Int64 = 0
        for entry in entries {
            let name = entry.lastPathComponent
            if skipExactNames.contains(name) {
                continue
            }
            if skipPrefixes.contains(where: { name.hasPrefix($0) }) {
                continue
            }
            total += LCAppStorageSizeStore.calculateAllocatedSize(at: entry) ?? 0
        }
        return total
    }

    private nonisolated static func estimateExpiredChildrenBytes(
        at directoryURL: URL,
        olderThan graceInterval: TimeInterval,
        now: Date
    ) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard !isSymbolicLink(at: directoryURL),
              fm.fileExists(atPath: directoryURL.path, isDirectory: &isDir),
              isDir.boolValue,
              let entries = try? fm.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: []
              ) else {
            return 0
        }

        var total: Int64 = 0
        for entry in entries {
            guard let modDate = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now.timeIntervalSince(modDate) > graceInterval else {
                continue
            }
            total += LCAppStorageSizeStore.calculateAllocatedSize(at: entry) ?? 0
        }
        return total
    }

    // MARK: - Low-Level Utilities

    private nonisolated static func isSymbolicLink(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType else {
            return false
        }
        return type == .typeSymbolicLink
    }

    private nonisolated static func isRecentExportOrTempItem(_ url: URL, name: String, now: Date) -> Bool {
        let isCandidateExport = recentTempWorkPrefixes.contains(where: { name.hasPrefix($0) })
            || name.hasSuffix(" Icon.png")
            || name.hasSuffix(".ipa")
            || name.hasSuffix(".zip")
        guard isCandidateExport else {
            return false
        }
        guard let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else {
            return false
        }
        return now.timeIntervalSince(modDate) < recentExportGraceInterval
    }

    private nonisolated static func uniquePaths(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls {
            let std = url.standardizedFileURL.path
            if seen.insert(std).inserted {
                result.append(url)
            }
        }
        return result
    }
}
