//
//  LCAppSettingsStorageModels.swift
//  LiveContainerSwiftUI
//

import Foundation
import SwiftUI

extension LCAppSettingsView {
    func refreshAppStorageMetrics() async {
        guard !isStorageLoading else {
            return
        }
        guard let bundlePath = appInfo.bundlePath() else {
            appOriginalSizeBytes = nil
            appDataSizeBytes = nil
            appTotalSizeBytes = nil
            reclaimableCacheBytes = nil
            return
        }

        isStorageLoading = true
        defer { isStorageLoading = false }

        let containerTargets = model.uiContainers.map { container in
            LCAppContainerTarget(url: container.containerURL, needsSecurityScope: container.storageBookMark != nil)
        }

        do {
            let metrics = try await Task.detached(priority: .utility) {
                try lcCalculateAppStorageMetrics(bundlePath: bundlePath, containerTargets: containerTargets)
            }.value
            appOriginalSizeBytes = metrics.appOriginalSize
            appDataSizeBytes = metrics.appDataSize
            appTotalSizeBytes = metrics.totalSize
            reclaimableCacheBytes = await LCCacheCleaner.estimateReclaimableBytes(for: model)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func clearAppCacheAndTemp() async {
        guard !isClearingCacheAndTemp else {
            return
        }
        guard !isAppOrContainerRunning else {
            errorInfo = "Stop the running app before clearing its cache and temporary files."
            errorShow = true
            return
        }

        isClearingCacheAndTemp = true
        defer { isClearingCacheAndTemp = false }

        let summary = await LCCacheCleaner.cleanApp(model)
        if let relativeBundlePath = appInfo.relativeBundlePath {
            LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: false)
        }
        LCAppStorageSizeStore.shared.requestScan(for: model, highPriority: true)

        if summary.bytesFreed > 0 || summary.itemsRemoved > 0 {
            let freedText = LCAppStorageSizeStore.formatBytes(summary.bytesFreed)
            if !summary.skippedRunningContainers.isEmpty {
                successInfo = "Cleared \(summary.itemsRemoved) cache/temp item(s), freed \(freedText) (\(summary.skippedRunningContainers.count) running container(s) skipped)."
            } else {
                successInfo = "Cleared \(summary.itemsRemoved) cache/temp item(s), freed \(freedText)."
            }
        } else if !summary.skippedRunningContainers.isEmpty {
            successInfo = "Skipped \(summary.skippedRunningContainers.count) running container(s). Stop the app first to clear its cache."
        } else if let firstWarning = summary.warnings.first {
            successInfo = firstWarning
        } else {
            successInfo = "No cache/temp files were found."
        }
        successShow = true
        await refreshAppStorageMetrics()
    }

    func resetAutoCleanStats() {
        appInfo.resetAutoCleanStats()
        model.objectWillChange.send()
        successInfo = "Auto-clean stats reset."
        successShow = true
    }
}

struct LCAppContainerTarget: Sendable {
    let url: URL
    let needsSecurityScope: Bool
}

struct LCAppStorageMetrics: Sendable {
    let appOriginalSize: Int64
    let appDataSize: Int64
    let totalSize: Int64
}

struct LCCacheCleanupResult: Sendable {
    let removedItemCount: Int
    let removedBytes: Int64
    
    static let empty = LCCacheCleanupResult(removedItemCount: 0, removedBytes: 0)
    
    static func +(lhs: LCCacheCleanupResult, rhs: LCCacheCleanupResult) -> LCCacheCleanupResult {
        LCCacheCleanupResult(
            removedItemCount: lhs.removedItemCount + rhs.removedItemCount,
            removedBytes: lhs.removedBytes + rhs.removedBytes
        )
    }
}

func lcCalculateAppStorageMetrics(bundlePath: String, containerTargets: [LCAppContainerTarget]) throws -> LCAppStorageMetrics {
    let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
    let appBundleSize = (try? lcCalculateItemSize(at: bundleURL)) ?? 0
    let generatedCacheSize = lcCalculateGeneratedBundleCacheSize(bundleURL: bundleURL)
    let appOriginalSize = max(0, appBundleSize - generatedCacheSize)

    var appDataSize: Int64 = 0
    for target in containerTargets {
        let didAccess: Bool
        if target.needsSecurityScope {
            didAccess = target.url.startAccessingSecurityScopedResource()
            if !didAccess {
                continue
            }
        } else {
            didAccess = false
        }

        appDataSize += (try? lcCalculateItemSize(at: target.url)) ?? 0

        if didAccess {
            target.url.stopAccessingSecurityScopedResource()
        }
    }

    return LCAppStorageMetrics(
        appOriginalSize: appOriginalSize,
        appDataSize: appDataSize,
        totalSize: appOriginalSize + appDataSize
    )
}

func lcCalculateGeneratedBundleCacheSize(bundleURL: URL) -> Int64 {
    let generatedCacheFileNames = [
        "LCAppIconLight.png",
        "LCAppIconDark.png",
        "LiveContainer.tmp"
    ]
    return generatedCacheFileNames.reduce(into: Int64(0)) { partialResult, fileName in
        let fileURL = bundleURL.appendingPathComponent(fileName)
        partialResult += (try? lcCalculateItemSize(at: fileURL)) ?? 0
    }
}

func lcCalculateItemSize(at url: URL) throws -> Int64 {
    let fm = FileManager.default
    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
        return 0
    }

    let resourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey,
        .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey,
        .fileSizeKey
    ]

    if !isDirectory.boolValue {
        do {
            let values = try url.resourceValues(forKeys: resourceKeys)
            guard values.isRegularFile == true else {
                return 0
            }
            let fileSize = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0
            return Int64(fileSize)
        } catch {
            if lcIsNoSuchFileError(error) {
                return 0
            }
            throw error
        }
    }

    guard let enumerator = fm.enumerator(
        at: url,
        includingPropertiesForKeys: Array(resourceKeys),
        options: [],
        errorHandler: nil
    ) else {
        return 0
    }

    var totalSize: Int64 = 0
    for case let fileURL as URL in enumerator {
        do {
            let values = try fileURL.resourceValues(forKeys: resourceKeys)
            guard values.isRegularFile == true else {
                continue
            }
            let fileSize = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0
            totalSize += Int64(fileSize)
        } catch {
            if lcIsNoSuchFileError(error) {
                continue
            }
            throw error
        }
    }
    return totalSize
}

func lcClearAppCacheAndTemp(bundlePath: String, containerTargets: [LCAppContainerTarget]) throws -> LCCacheCleanupResult {
    let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
    var cleanupResult = LCCacheCleanupResult.empty
    
    cleanupResult = cleanupResult + (try lcRemoveItemIfExists(at: bundleURL.appendingPathComponent("LiveContainer.tmp")))

    for target in containerTargets {
        let didAccess: Bool
        if target.needsSecurityScope {
            didAccess = target.url.startAccessingSecurityScopedResource()
            if !didAccess {
                continue
            }
        } else {
            didAccess = false
        }

        cleanupResult = cleanupResult + (try lcClearDirectoryContentsIfExists(at: target.url.appendingPathComponent("Library/Caches", isDirectory: true)))
        cleanupResult = cleanupResult + (try lcClearDirectoryContentsIfExists(at: target.url.appendingPathComponent("tmp", isDirectory: true)))

        if didAccess {
            target.url.stopAccessingSecurityScopedResource()
        }
    }

    return cleanupResult
}

func lcClearDirectoryContentsIfExists(at directoryURL: URL) throws -> LCCacheCleanupResult {
    let fm = FileManager.default
    let resolvedURL: URL
    if let destination = try? fm.destinationOfSymbolicLink(atPath: directoryURL.path) {
        if destination.hasPrefix("/") {
            resolvedURL = URL(fileURLWithPath: destination, isDirectory: true)
        } else {
            resolvedURL = directoryURL.deletingLastPathComponent()
                .appendingPathComponent(destination, isDirectory: true)
                .standardizedFileURL
        }
    } else {
        resolvedURL = directoryURL
    }

    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: resolvedURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        return .empty
    }

    let children: [URL]
    do {
        children = try fm.contentsOfDirectory(
            at: resolvedURL,
            includingPropertiesForKeys: nil,
            options: []
        )
    } catch {
        if lcIsNoSuchFileError(error) {
            return .empty
        }
        throw error
    }

    var removedCount = 0
    var removedBytes: Int64 = 0
    for childURL in children {
        let childSize = (try? lcCalculateItemSize(at: childURL)) ?? 0
        do {
            try fm.removeItem(at: childURL)
            removedCount += 1
            removedBytes += childSize
        } catch {
            if lcIsNoSuchFileError(error) {
                continue
            }
            continue
        }
    }

    return LCCacheCleanupResult(removedItemCount: removedCount, removedBytes: removedBytes)
}

func lcRemoveItemIfExists(at url: URL) throws -> LCCacheCleanupResult {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path) else {
        return .empty
    }
    let removedSize = (try? lcCalculateItemSize(at: url)) ?? 0
    do {
        try fm.removeItem(at: url)
    } catch {
        if lcIsNoSuchFileError(error) {
            return .empty
        }
        throw error
    }
    return LCCacheCleanupResult(removedItemCount: 1, removedBytes: removedSize)
}

private func lcIsNoSuchFileError(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain {
        return nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError
    }
    if nsError.domain == NSPOSIXErrorDomain {
        return nsError.code == Int(POSIXErrorCode.ENOENT.rawValue)
    }
    return false
}
