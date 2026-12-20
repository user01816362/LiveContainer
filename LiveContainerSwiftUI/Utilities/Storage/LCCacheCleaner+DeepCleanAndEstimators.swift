//
//  LCCacheCleaner+DeepCleanAndEstimators.swift
//  LiveContainerSwiftUI
//

import Foundation
import WebKit

extension LCCacheCleaner {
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
}
