//
//  LCCacheCleaner+FSWalkers.swift
//  LiveContainerSwiftUI
//

import Foundation

extension LCCacheCleaner {
    // MARK: - Off-Main Filesystem Cleanup Helpers

    nonisolated static func cleanContainerTier1(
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

    nonisolated static func cleanSharedAppGroupCaches(includeUserManagedAssets: Bool) -> RawCleanMetrics {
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

    nonisolated static func cleanHostTempDirectory(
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

    nonisolated static func cleanHostCachesDirectory(includeUserManagedAssets: Bool) -> RawCleanMetrics {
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

    nonisolated static func cleanUserManagedAssets(in cachesURL: URL) -> RawCleanMetrics {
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

    nonisolated static func cleanDirectoryChildrenPreservingInode(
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

    nonisolated static func cleanExpiredDirectoryChildren(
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

    nonisolated static func removeSingleItemSafely(at url: URL) -> RawCleanMetrics {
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

    nonisolated static func estimateContainerTier1Bytes(target: ContainerCleanTarget) -> Int64 {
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

    nonisolated static func estimateSharedAppGroupCachesBytes() -> Int64 {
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

    nonisolated static func estimateHostTempSafeBytes(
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

    nonisolated static func estimateHostCachesSafeBytes() -> Int64 {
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

    nonisolated static func estimateUserManagedAssetsBytes(in cachesURL: URL) -> Int64 {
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

    nonisolated static func estimateExpiredChildrenBytes(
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

    nonisolated static func uniquePaths(_ urls: [URL]) -> [URL] {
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
