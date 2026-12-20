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
    nonisolated static let userManagedAssetsPrefix = "com.apple.UserManagedAssets"
    nonisolated static let recentExportGraceInterval: TimeInterval = 3600
    nonisolated static let protectedHostCacheNames: Set<String> = [
        "LCDownloads",
        "StudioModuleCache",
        "LCDebugSessions",
        LCAppStorageSizeStore.cacheFileName,
        "BuiltInSideStoreIconCache"
    ]
    nonisolated static let recentTempWorkPrefixes: [String] = [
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

    struct ContainerCleanTarget: Sendable {
        let folderName: String
        let displayLabel: String
        let containerURL: URL
        let isExternal: Bool
        let isBuiltInSideStore: Bool
        let stopAccess: @Sendable () -> Void
    }

    struct AppCleanPlan: Sendable {
        let relativeBundlePath: String
        let bundlePath: String?
        let isBuiltInSideStore: Bool
        let targets: [ContainerCleanTarget]
        let skippedRunning: [String]
        let warnings: [String]
    }

    struct RawCleanMetrics: Sendable {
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

    // MARK: - MainActor Plan & WebKit Helpers

    @MainActor
    static func collectAllApps(sharedModel: SharedModel) -> [LCAppModel] {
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
    static func isContainerRunning(container: LCContainer, appIsRunning: Bool) -> Bool {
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
    static func buildCleanPlan(for app: LCAppModel, redactAppName: Bool) -> AppCleanPlan {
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
    static func discoverUnusedDataFolders(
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
    static func purgeWebKitStores(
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
    static func countExistingWebKitStores(forContainerFolderNames folderNames: [String]) async -> Int {
        await matchingWebKitStoreUUIDs(forContainerFolderNames: folderNames).count
    }
}
