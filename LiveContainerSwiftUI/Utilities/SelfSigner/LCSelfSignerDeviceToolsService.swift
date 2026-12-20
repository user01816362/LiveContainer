//
//  LCSelfSignerDeviceToolsService.swift
//  LiveContainerSwiftUI
//
//  Manages Cryptex1 Developer Disk Image asset caching, personalization/mounting,
//  and persistent Location Simulation sessions via LCSelfSignerDeviceBridge.
//

import Foundation

actor LCSelfSignerDeviceToolsService {
    static let shared = LCSelfSignerDeviceToolsService()

    private static let cryptexFolder = "PersonalizedImages/Xcode_iOS_DDI_Cryptex"
    private static let requiredRestoreFiles: [String] = [
        "BuildManifest.plist",
        "Image.dmg",
        "Image.dmg.trustcache",
        "Image.dmg.cryptex_info",
        "Image.dmg.root_hash"
    ]

    private var currentStatus = LCDeviceToolsStatus()

    private init() {
        currentStatus.ddiCachedLocally = Self.areRestoreFilesCached(in: Self.restoreDirectoryURL())
    }

    // MARK: - Public API

    func refreshStatus(
        rpPairingData: Data?,
        cachedPort: UInt16?
    ) async -> LCDeviceToolsStatus {
        currentStatus.ddiCachedLocally = Self.areRestoreFilesCached(in: Self.restoreDirectoryURL())

        guard let rpPairingData, !rpPairingData.isEmpty else {
            currentStatus.ddiMounted = false
            currentStatus.ddiVersion = nil
            return currentStatus
        }

        do {
            let query = try await LCSelfSignerDeviceBridge.shared.queryMountedDDI(
                rpPairingData: rpPairingData,
                cachedPort: cachedPort
            )
            currentStatus.ddiMounted = query.mounted
            currentStatus.ddiVersion = query.version
        } catch {
            // Preserve last known mounted/location state when device is temporarily unreachable.
        }

        return currentStatus
    }

    func ensureAndMountDDI(
        rpPairingData: Data,
        cachedPort: UInt16?,
        progress: (@Sendable (String) -> Void)?
    ) async throws -> (version: String?, resolvedPort: UInt16) {
        progress?("Checking local loopback tunnel…")
        try await LCSelfSignerWireGuardServer.ensureLoopbackReady()

        progress?("Checking Developer Disk Image status…")
        let existing = try await LCSelfSignerDeviceBridge.shared.queryMountedDDI(
            rpPairingData: rpPairingData,
            cachedPort: cachedPort
        )
        let activePort = existing.resolvedPort
        if existing.mounted {
            currentStatus.ddiMounted = true
            currentStatus.ddiVersion = existing.version
            currentStatus.ddiCachedLocally = Self.areRestoreFilesCached(in: Self.restoreDirectoryURL())
            progress?("Developer Disk Image is already mounted.")
            return (existing.version, activePort)
        }

        let restoreDir = Self.restoreDirectoryURL()
        if !Self.areRestoreFilesCached(in: restoreDir) {
            try await downloadMissingCryptexAssets(into: restoreDir, progress: progress)
        }
        currentStatus.ddiCachedLocally = true

        progress?("Personalizing and mounting Cryptex1 Developer Disk Image…")
        let installed = try await LCSelfSignerDeviceBridge.shared.installCryptex1DDI(
            restoreDirURL: restoreDir,
            rpPairingData: rpPairingData,
            cachedPort: activePort
        )

        currentStatus.ddiMounted = true
        currentStatus.ddiVersion = installed.version
        progress?("Developer Disk Image mounted.")
        return (installed.version, installed.resolvedPort)
    }

    func setLocation(
        latitude: Double,
        longitude: Double,
        label: String?,
        rpPairingData: Data,
        cachedPort: UInt16?,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws -> (status: LCDeviceToolsStatus, resolvedPort: UInt16) {
        progress?("Checking local loopback tunnel…")
        try await LCSelfSignerWireGuardServer.ensureLoopbackReady()

        var portToUse = cachedPort

        if !currentStatus.ddiMounted {
            let mounted = try await ensureAndMountDDI(
                rpPairingData: rpPairingData,
                cachedPort: cachedPort,
                progress: progress
            )
            portToUse = mounted.resolvedPort
        }

        progress?("Applying simulated location…")
        let resolvedPort = try await LCSelfSignerDeviceBridge.shared.setSimulatedLocation(
            latitude: latitude,
            longitude: longitude,
            rpPairingData: rpPairingData,
            cachedPort: portToUse
        )

        currentStatus.ddiMounted = true
        currentStatus.isSimulatingLocation = true
        currentStatus.simulatedLatitude = latitude
        currentStatus.simulatedLongitude = longitude
        currentStatus.simulatedLabel = label
        return (currentStatus, resolvedPort)
    }

    /// Lightweight location update over an already-mounted DDI and active LocationSimulation handle.
    func streamLocation(
        latitude: Double,
        longitude: Double,
        rpPairingData: Data,
        cachedPort: UInt16? = nil
    ) async throws {
        _ = try await LCSelfSignerDeviceBridge.shared.setSimulatedLocation(
            latitude: latitude,
            longitude: longitude,
            rpPairingData: rpPairingData,
            cachedPort: cachedPort
        )
        currentStatus.isSimulatingLocation = true
        currentStatus.simulatedLatitude = latitude
        currentStatus.simulatedLongitude = longitude
    }

    func clearLocation() async throws -> LCDeviceToolsStatus {
        try await LCSelfSignerDeviceBridge.shared.clearSimulatedLocation()
        currentStatus.isSimulatingLocation = false
        currentStatus.simulatedLatitude = nil
        currentStatus.simulatedLongitude = nil
        currentStatus.simulatedLabel = nil
        return currentStatus
    }

    func ddiCacheSizeBytes() -> Int64 {
        let restoreDir = Self.restoreDirectoryURL()
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: restoreDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += Int64(size)
        }
        return total
    }

    func clearLocalDDICache() throws {
        let restoreDir = Self.restoreDirectoryURL()
        if FileManager.default.fileExists(atPath: restoreDir.path) {
            try FileManager.default.removeItem(at: restoreDir)
        }
        currentStatus.ddiCachedLocally = false
    }

    // MARK: - Cryptex1 Asset Caching & Downloads

    private static func restoreDirectoryURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("SelfSigner", isDirectory: true)
            .appendingPathComponent("DDI", isDirectory: true)
            .appendingPathComponent("Restore", isDirectory: true)
    }

    private static func areRestoreFilesCached(in directory: URL) -> Bool {
        requiredRestoreFiles.allSatisfy { fileName in
            let path = directory.appendingPathComponent(fileName).path
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value else {
                return false
            }
            return size > 0
        }
    }

    private static func candidateURLs(for fileName: String) -> [URL] {
        let relativePath = "\(cryptexFolder)/\(fileName)"
        return [
            "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/refs/heads/main/\(relativePath)",
            "https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/\(relativePath)",
            "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/\(relativePath)"
        ].compactMap(URL.init(string:))
    }

    private func downloadMissingCryptexAssets(
        into restoreDir: URL,
        progress: (@Sendable (String) -> Void)?
    ) async throws {
        try FileManager.default.createDirectory(at: restoreDir, withIntermediateDirectories: true)

        let missing = Self.requiredRestoreFiles.filter { fileName in
            let path = restoreDir.appendingPathComponent(fileName).path
            let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0
            return size <= 0
        }
        guard !missing.isEmpty else { return }

        let total = missing.count
        for (index, fileName) in missing.enumerated() {
            try Task.checkCancellation()
            progress?("Downloading \(fileName) (\(index + 1)/\(total))…")
            let urls = Self.candidateURLs(for: fileName)
            let downloadedTempURL = try await downloadFileWithFallback(fileName: fileName, urls: urls)
            let destination = restoreDir.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: downloadedTempURL, to: destination)
        }
    }

    private func downloadFileWithFallback(fileName: String, urls: [URL]) async throws -> URL {
        var lastError: Error?

        for url in urls {
            try Task.checkCancellation()
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 120
                let (tempURL, response) = try await URLSession.shared.download(for: request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    try? FileManager.default.removeItem(at: tempURL)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    lastError = LCSelfSignerError.ddiFailed("Failed to download \(fileName) (HTTP \(code)).")
                    continue
                }
                let size = ((try? FileManager.default.attributesOfItem(atPath: tempURL.path))?[.size] as? NSNumber)?.int64Value ?? 0
                guard size > 0 else {
                    try? FileManager.default.removeItem(at: tempURL)
                    lastError = LCSelfSignerError.ddiFailed("Downloaded \(fileName) was empty.")
                    continue
                }
                return tempURL
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
            }
        }

        throw LCSelfSignerError.ddiFailed(
            lastError?.localizedDescription ?? "Unable to download Developer Disk Image asset \(fileName)."
        )
    }
}
