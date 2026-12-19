import Combine
import Foundation

struct LCAppStorageItem: Identifiable, Sendable {
    let id: UUID

    let appModel: LCAppModel
    let bundleSize: Int64?
    let containersSize: Int64
    let reclaimableCacheBytes: Int64

    let totalSize: Int64

    let containerDetails: [LCAppStorageContainerItem]
}

struct LCAppStorageContainerItem: Identifiable, Sendable {
    let id: UUID
    let folderName: String
    let name: String
    let size: Int64
    let isExternalContainer: Bool
}

struct LCStorageBreakdown: Sendable {
    let totalSize: Int64
    let appBundleSize: Int64
    let containersSize: Int64
    let temporaryFilesSize: Int64
    let appGroupSize: Int64
    let modulesSize: Int64
    let dumpsSize: Int64
    let otherSize: Int64
    let reclaimableCacheAndTempSize: Int64
    let deviceAvailableBytes: Int64?

    let appItems: [LCAppStorageItem]
}

@MainActor
final class LCStorageManagementModel: ObservableObject {
    @Published var breakdown: LCStorageBreakdown?
    @Published var isCalculating = false
    @Published var errorInfo: String?

    private struct ContainerSnapshot: Sendable {
        let folderName: String
        let name: String
        let url: URL
        let bookmarkResolved: Bool
        let isExternal: Bool
    }

    private struct AppSnapshot: Sendable {
        let appModel: LCAppModel
        let displayName: String
        let bundlePath: String?
        let isBuiltInSideStore: Bool
        let reclaimableCacheBytes: Int64
        let containers: [ContainerSnapshot]
    }

    private struct AppItemComputation: Sendable {
        let item: LCAppStorageItem
        let displayName: String
        let containersOnDocRootsSize: Int64
    }

    func refresh(apps: [LCAppModel], hiddenApps: [LCAppModel]) async {
        guard !isCalculating else {
            return
        }

        isCalculating = true
        defer { isCalculating = false }
        errorInfo = nil

        let sharedModel = DataManager.shared.model
        var allApps = sharedModel.isHiddenAppUnlocked ? (apps + hiddenApps) : apps
        if UserDefaults.sideStoreExist() {
            allApps.append(LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared))
        }

        async let globalReclaimableTask = LCCacheCleaner.estimateGlobalReclaimableBytes(sharedModel: sharedModel)

        var reclaimableByApp: [ObjectIdentifier: Int64] = [:]
        reclaimableByApp.reserveCapacity(allApps.count)
        for app in allApps {
            reclaimableByApp[ObjectIdentifier(app)] = await LCCacheCleaner.estimateReclaimableBytes(for: app)
        }

        let snapshots = allApps.map { model in
            AppSnapshot(
                appModel: model,
                displayName: model.displayName,
                bundlePath: model.appInfo.bundlePath(),
                isBuiltInSideStore: model.appInfo is BuiltInSideStoreAppInfo,
                reclaimableCacheBytes: reclaimableByApp[ObjectIdentifier(model)] ?? 0,
                containers: model.uiContainers.map { container in
                    ContainerSnapshot(
                        folderName: container.folderName,
                        name: container.name,
                        url: container.containerURL,
                        bookmarkResolved: container.bookmarkResolved,
                        isExternal: container.storageBookMark != nil
                    )
                }
            )
        }

        let globalReclaimable = await globalReclaimableTask

        do {
            breakdown = try await Self.calculateBreakdown(
                from: snapshots,
                reclaimableCacheAndTempSize: globalReclaimable
            )
        } catch {
            errorInfo = error.localizedDescription
        }
    }

    private enum StorageCategory: Sendable {
        case appBundle
        case containers
        case temporaryFiles
        case appGroup
        case modules
        case dumps
    }

    nonisolated private static func calculateBreakdown(
        from snapshots: [AppSnapshot],
        reclaimableCacheAndTempSize: Int64
    ) async throws -> LCStorageBreakdown {
        let computations = try await calculateAppItems(from: snapshots)
        let appItems = computations.map(\.item)

        var sizesByCategory: [StorageCategory: Int64] = [:]

        let knownRoots = uniquePaths([LCPath.docPath, LCPath.lcGroupDocPath])
        let appGroupRoots = uniquePaths([LCPath.appGroupPath, LCPath.lcGroupAppGroupPath])
        let moduleRoots = uniquePaths([LCPath.modulePath, LCPath.lcGroupModulePath])
        let dumpRoots = uniquePaths([LCPath.dumpsPath, LCPath.lcGroupDumpsPath])

        sizesByCategory[.appBundle] = 0
        sizesByCategory[.containers] = 0

        let builtInSideStoreIDs = Set(snapshots.filter(\.isBuiltInSideStore).map { ObjectIdentifier($0.appModel) })
        var containersOnDocRootsSize: Int64 = 0
        var countedGuestTmpFolders = Set<String>()

        for snapshot in snapshots {
            for container in snapshot.containers where !container.isExternal && !container.folderName.isEmpty {
                countedGuestTmpFolders.insert(container.folderName)
            }
        }

        for comp in computations {
            let appItem = comp.item
            if !builtInSideStoreIDs.contains(ObjectIdentifier(appItem.appModel)) {
                sizesByCategory[.appBundle]! += appItem.bundleSize ?? 0
            }

            for containerDetail in appItem.containerDetails {
                if containerDetail.isExternalContainer {
                    continue
                }
                sizesByCategory[.containers]! += containerDetail.size
            }
            containersOnDocRootsSize += comp.containersOnDocRootsSize
        }

        let excludedTmpFolders = countedGuestTmpFolders
        try await withThrowingTaskGroup(of: (StorageCategory, Int64).self) { group in
            group.addTask(priority: .utility) {
                // Exclude guest container `<host_TMPDIR>/<folderName>` subdirectories already counted in per-app containers.
                (.temporaryFiles, try await calculateSize(
                    at: FileManager.default.temporaryDirectory,
                    excludingTopLevelNames: excludedTmpFolders
                ))
            }

            group.addTask(priority: .utility) {
                (.appGroup, try await calculateCombinedSize(of: appGroupRoots))
            }

            group.addTask(priority: .utility) {
                // Surface modules as a top-level bucket so managed module storage does not disappear into Other.
                (.modules, try await calculateCombinedSize(of: moduleRoots))
            }

            group.addTask(priority: .utility) {
                (.dumps, try await calculateCombinedSize(of: dumpRoots))
            }

            for try await (category, size) in group {
                sizesByCategory[category] = size
            }
        }

        let appBundleSize = sizesByCategory[.appBundle] ?? 0
        let containersSize = sizesByCategory[.containers] ?? 0
        let temporaryFilesSize = sizesByCategory[.temporaryFiles] ?? 0
        let appGroupSize = sizesByCategory[.appGroup] ?? 0
        let modulesSize = sizesByCategory[.modules] ?? 0
        let dumpsSize = sizesByCategory[.dumps] ?? 0
        let knownRootsSize = try await calculateCombinedSize(of: knownRoots)
        var librarySize: Int64 = 0
        if let libraryPath = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
            librarySize = try await calculateSize(at: libraryPath)
        }

        // Subtract only container bytes located inside knownRoots (excluding host-tmp bytes) so residual Other stays exact.
        let residualOtherSize = max(0, knownRootsSize - appBundleSize - containersOnDocRootsSize - appGroupSize - modulesSize - dumpsSize)
        let otherSize = residualOtherSize + librarySize

        let deviceAvailableBytes: Int64? = {
            let values = try? LCPath.docPath.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            return values?.volumeAvailableCapacityForImportantUsage
        }()

        return LCStorageBreakdown(
            totalSize: appBundleSize + containersSize + temporaryFilesSize + appGroupSize + modulesSize + dumpsSize + otherSize,
            appBundleSize: appBundleSize,
            containersSize: containersSize,
            temporaryFilesSize: temporaryFilesSize,
            appGroupSize: appGroupSize,
            modulesSize: modulesSize,
            dumpsSize: dumpsSize,
            otherSize: otherSize,
            reclaimableCacheAndTempSize: reclaimableCacheAndTempSize,
            deviceAvailableBytes: deviceAvailableBytes,
            appItems: appItems
        )
    }

    nonisolated private static func calculateAppItem(
        from input: AppSnapshot
    ) async throws -> AppItemComputation {
        var containerDetails: [LCAppStorageContainerItem] = []
        containerDetails.reserveCapacity(input.containers.count)

        let hostTmpDir = FileManager.default.temporaryDirectory
        var containersSize: Int64 = 0
        var containersOnDocRootsSize: Int64 = 0

        for container in input.containers {
            var didStartAccess = false
            if container.bookmarkResolved || container.isExternal {
                didStartAccess = container.url.startAccessingSecurityScopedResource()
            }

            let containerDirSize = try await calculateSize(at: container.url)

            if didStartAccess {
                container.url.stopAccessingSecurityScopedResource()
            }

            var guestTmpSize: Int64 = 0
            if !container.isExternal && !container.folderName.isEmpty {
                let guestTmpURL = hostTmpDir.appendingPathComponent(container.folderName, isDirectory: true)
                guestTmpSize = try await calculateSize(at: guestTmpURL)
            }

            let combinedContainerSize = containerDirSize + guestTmpSize

            if !container.isExternal {
                containersSize += combinedContainerSize
                containersOnDocRootsSize += containerDirSize
            }
            containerDetails.append(
                LCAppStorageContainerItem(
                    id: UUID(),
                    folderName: container.folderName,
                    name: container.name,
                    size: combinedContainerSize,
                    isExternalContainer: container.isExternal
                )
            )
        }

        let bundleSize: Int64?
        if let bundlePath = input.bundlePath {
            bundleSize = try await calculateSize(at: URL(fileURLWithPath: bundlePath))
        } else {
            bundleSize = nil
        }

        let totalSize: Int64
        if input.isBuiltInSideStore {
            totalSize = containersSize
        } else {
            totalSize = (bundleSize ?? 0) + containersSize
        }

        let item = LCAppStorageItem(
            id: UUID(),
            appModel: input.appModel,
            bundleSize: bundleSize,
            containersSize: containersSize,
            reclaimableCacheBytes: input.reclaimableCacheBytes,
            totalSize: totalSize,
            containerDetails: containerDetails
        )

        return AppItemComputation(
            item: item,
            displayName: input.displayName,
            containersOnDocRootsSize: containersOnDocRootsSize
        )
    }

    nonisolated private static func calculateAppItems(
        from inputs: [AppSnapshot]
    ) async throws -> [AppItemComputation] {
        var computations: [AppItemComputation] = []
        computations.reserveCapacity(inputs.count)

        try await withThrowingTaskGroup(of: AppItemComputation.self) { group in
            for input in inputs {
                group.addTask(priority: .utility) {
                    try await calculateAppItem(from: input)
                }
            }

            for try await comp in group {
                computations.append(comp)
            }
        }

        return computations.sorted {
            if $0.item.totalSize == $1.item.totalSize {
                return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
            }
            return $0.item.totalSize > $1.item.totalSize
        }
    }

    nonisolated private static func calculateCombinedSize(of urls: [URL]) async throws -> Int64 {
        try await withThrowingTaskGroup(of: Int64.self) { group in
            for url in uniquePaths(urls) {
                group.addTask(priority: .utility) {
                    try await calculateSize(at: url)
                }
            }

            var totalSize: Int64 = 0
            for try await size in group {
                totalSize += size
            }
            return totalSize
        }
    }

    nonisolated private static func uniquePaths(_ urls: [URL]) -> [URL] {
        var seenPaths = Set<String>()
        var uniqueURLs: [URL] = []

        for url in urls {
            let standardizedPath = url.standardizedFileURL.path
            guard seenPaths.insert(standardizedPath).inserted else {
                continue
            }
            uniqueURLs.append(url)
        }

        return uniqueURLs
    }

    nonisolated private static func calculateSize(
        at url: URL,
        excludingTopLevelNames: Set<String> = []
    ) async throws -> Int64 {
        try Task.checkCancellation()
        guard let size = LCAppStorageSizeStore.calculateAllocatedSize(
            at: url,
            excludingTopLevelNames: excludingTopLevelNames
        ) else {
            throw CancellationError()
        }
        return size
    }
}
