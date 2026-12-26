//  LCOSInstalledAppsService.swift
//  LiveContainerSwiftUI
//
//  Device-wide installed-app inventory with per-app bundle and, where
//  accessible, data-container sizes. iOS sandboxing prevents reading other
//  apps' data containers; inaccessible values are reported as nil.

import Foundation

struct LCOSInstalledApp: Identifiable, Sendable {
    let id: String
    let displayName: String
    let bundleID: String
    let version: String
    let bundleURL: URL?
    let containerURL: URL?
    let isSystemApp: Bool
    let bundleBytes: Int64?
    let dataBytes: Int64?

    var totalBytes: Int64? {
        guard let bundleBytes else { return dataBytes }
        return bundleBytes + (dataBytes ?? 0)
    }
}

enum LCOSInstalledAppsService {
    static func load() async -> [LCOSInstalledApp] {
        await Task.detached(priority: .userInitiated) {
            let entries = LCOSInstalledAppsProbe.installedApplications()
            let results: [LCOSInstalledApp] = entries.map { entry in
                LCOSInstalledApp(
                    id: entry.bundleID,
                    displayName: entry.displayName,
                    bundleID: entry.bundleID,
                    version: entry.version,
                    bundleURL: entry.bundleURL,
                    containerURL: entry.containerURL,
                    isSystemApp: entry.isSystemApp,
                    bundleBytes: entry.bundleURL.flatMap(directorySize(at:)),
                    dataBytes: entry.containerURL.flatMap(directorySize(at:))
                )
            }
            return results.sorted { lhs, rhs in
                let l = lhs.totalBytes ?? -1
                let r = rhs.totalBytes ?? -1
                if l != r { return l > r }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
        }.value
    }

    private static func directorySize(at url: URL) -> Int64? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return nil }
        var total: Int64 = 0
        var foundReadableFile = false
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            foundReadableFile = true
            total += Int64(size)
        }
        return foundReadableFile ? total : nil
    }
}
