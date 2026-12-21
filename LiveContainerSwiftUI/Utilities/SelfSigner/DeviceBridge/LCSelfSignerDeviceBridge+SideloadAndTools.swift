//
//  LCSelfSignerDeviceBridge+SideloadAndTools.swift
//  LiveContainerSwiftUI
//
//  RSD device services: Misagent provisioning profiles, AFC + InstallationProxy
//  sideloading/uninstallation/listing, Cryptex1 Developer Disk Image mounting,
//  and DVT Location Simulation.
//

import Foundation
import IDevice

extension LCSelfSignerDeviceBridge {

    // MARK: - Provisioning Profiles (Misagent over RSD)

    func installProvisioningProfiles(
        _ profiles: [Data],
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> (installedCount: Int, resolvedPort: UInt16) {
        guard !profiles.isEmpty else {
            let port = try await resolveRPPairingPort(cachedPort: cachedPort)
            return (0, port)
        }

        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let installedCount: Int = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }
            var clientPtr: OpaquePointer?
            try Self.checkFFI(
                misagent_connect_rsd(adapter, handshake, &clientPtr),
                context: "misagent_connect_rsd"
            )
            guard let rawClient = clientPtr else {
                throw LCSelfSignerError.tunnelFailed("Misagent client handle was null.")
            }
            let client = LCMisagentClientBox(rawClient)

            var count = 0
            for profile in profiles {
                try profile.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                    try Self.checkFFI(
                        misagent_install(client.handle, base, profile.count),
                        context: "misagent_install"
                    )
                }
                count += 1
            }
            return count
        }

        return (installedCount, tunnel.resolvedPort)
    }

    func copyInstalledProvisioningProfiles(
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> ([Data], UInt16) {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let profiles: [Data] = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }
            var clientPtr: OpaquePointer?
            try Self.checkFFI(
                misagent_connect_rsd(adapter, handshake, &clientPtr),
                context: "misagent_connect_rsd"
            )
            guard let rawClient = clientPtr else {
                throw LCSelfSignerError.tunnelFailed("Misagent client handle was null.")
            }
            let client = LCMisagentClientBox(rawClient)

            var rawProfiles: UnsafeMutablePointer<UnsafeMutablePointer<UInt8>?>?
            var rawLengths: UnsafeMutablePointer<Int>?
            var count: Int = 0
            try Self.checkFFI(
                misagent_copy_all(client.handle, &rawProfiles, &rawLengths, &count),
                context: "misagent_copy_all"
            )
            guard let rawProfiles, let rawLengths, count > 0 else {
                return []
            }
            defer { misagent_free_profiles(rawProfiles, rawLengths, count) }

            var results: [Data] = []
            results.reserveCapacity(count)
            for i in 0..<count {
                guard let ptr = rawProfiles[i], rawLengths[i] > 0 else { continue }
                results.append(Data(bytes: ptr, count: rawLengths[i]))
            }
            return results
        }
        return (profiles, tunnel.resolvedPort)
    }

    // MARK: - Sideloading (AFC + InstallationProxy over RSD)

    func sideloadIPA(
        at ipaURL: URL,
        bundleID: String,
        isUpgrade: Bool,
        rpPairingData: Data,
        cachedPort: UInt16?,
        peerHost: String? = nil,
        progress: (@Sendable (Double, String) -> Void)?,
        onBeforeInstallProxyUpgrade: (@Sendable () -> Void)? = nil
    ) async throws -> UInt16 {
        let attrs = try FileManager.default.attributesOfItem(atPath: ipaURL.path)
        let totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard totalBytes > 0 else {
            throw LCSelfSignerError.invalidIPA("The signed IPA file at \(ipaURL.lastPathComponent) is empty.")
        }

        progress?(0.05, "Opening device tunnel…")
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort, host: peerHost ?? "10.7.0.1")
        let stagingName = "LC_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).ipa"
        let remotePath = "/PublicStaging/\(stagingName)"

        try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }

            // 1. Upload IPA in 256 KB chunks to /PublicStaging via AFC.
            progress?(0.10, "Connecting to device file transfer…")
            var afcPtr: OpaquePointer?
            try Self.checkFFI(
                afc_client_connect_rsd(adapter, handshake, &afcPtr),
                context: "afc_client_connect_rsd"
            )
            guard let rawAfc = afcPtr else {
                throw LCSelfSignerError.installationFailed("AFC client handle was null.")
            }
            let afc = LCAfcClientBox(rawAfc)

            if let mkdirErr = "/PublicStaging".withCString({ afc_make_directory(afc.handle, $0) }) {
                idevice_error_free(mkdirErr)
            }

            defer {
                if let rmErr = remotePath.withCString({ afc_remove_path(afc.handle, $0) }) {
                    idevice_error_free(rmErr)
                }
            }

            var afcFilePtr: OpaquePointer?
            try Self.checkFFI(
                remotePath.withCString { afc_file_open(afc.handle, $0, AfcWrOnly, &afcFilePtr) },
                context: "afc_file_open"
            )
            guard let rawAfcFile = afcFilePtr else {
                throw LCSelfSignerError.installationFailed("Unable to open AFC staging file.")
            }
            let afcFile = LCAfcFileBox(rawAfcFile)

            let fileHandle = try FileHandle(forReadingFrom: ipaURL)
            defer { try? fileHandle.close() }

            var uploadedBytes: Int64 = 0
            while true {
                let chunk = try fileHandle.read(upToCount: Self.afcChunkSize) ?? Data()
                if chunk.isEmpty { break }
                try chunk.withUnsafeBytes { rawBuf in
                    guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
                    try Self.checkFFI(
                        afc_file_write(afcFile.handle, base, chunk.count),
                        context: "afc_file_write"
                    )
                }
                uploadedBytes += Int64(chunk.count)
                let fraction = min(1.0, Double(uploadedBytes) / Double(totalBytes))
                progress?(0.10 + fraction * 0.45, "Uploading package (\(Int(fraction * 100))%)…")
            }

            if let closeErr = afcFile.close() {
                try Self.checkFFI(closeErr, context: "afc_file_close")
            }

            // 2. Install or upgrade via InstallationProxy with PackageType = Developer.
            progress?(0.56, isUpgrade ? "Upgrading \(bundleID)…" : "Installing \(bundleID)…")
            var instPtr: OpaquePointer?
            try Self.checkFFI(
                installation_proxy_connect_rsd(adapter, handshake, &instPtr),
                context: "installation_proxy_connect_rsd"
            )
            guard let rawInst = instPtr else {
                throw LCSelfSignerError.installationFailed("InstallationProxy handle was null.")
            }
            let instClient = LCInstallationProxyClientBox(rawInst)

            guard let dict = plist_new_dict(),
                  let devString = "Developer".withCString({ plist_new_string($0) }) else {
                throw LCSelfSignerError.installationFailed("Unable to construct installation options plist.")
            }
            let optionsBox = LCPlistBox(dict)
            "PackageType".withCString { keyPtr in
                plist_dict_set_item(optionsBox.handle, keyPtr, devString)
            }

            let progressBox = LCInstallProgressBox { pct in
                let clamped = min(100, Int(pct))
                let normalized = 0.56 + (Double(clamped) / 100.0) * 0.42
                progress?(normalized, isUpgrade ? "Upgrading (\(clamped)%)…" : "Installing (\(clamped)%)…")
            }

            if isUpgrade {
                onBeforeInstallProxyUpgrade?()
            }

            try withExtendedLifetime(progressBox) {
                let ctx = Unmanaged.passUnretained(progressBox).toOpaque()
                let err = remotePath.withCString { pathPtr -> UnsafeMutablePointer<IdeviceFfiError>? in
                    if isUpgrade {
                        return installation_proxy_upgrade_with_callback(
                            instClient.handle,
                            pathPtr,
                            optionsBox.handle,
                            lcInstallProgressTrampoline,
                            ctx
                        )
                    } else {
                        return installation_proxy_install_with_callback(
                            instClient.handle,
                            pathPtr,
                            optionsBox.handle,
                            lcInstallProgressTrampoline,
                            ctx
                        )
                    }
                }
                try Self.checkFFI(
                    err,
                    context: isUpgrade ? "installation_proxy_upgrade_with_callback" : "installation_proxy_install_with_callback",
                    mapAsInstallError: true
                )
            }
        }

        progress?(1.0, "Installed successfully.")
        return tunnel.resolvedPort
    }

    func uninstallApp(
        bundleID: String,
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> UInt16 {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }
            var instPtr: OpaquePointer?
            try Self.checkFFI(
                installation_proxy_connect_rsd(adapter, handshake, &instPtr),
                context: "installation_proxy_connect_rsd"
            )
            guard let rawInst = instPtr else {
                throw LCSelfSignerError.installationFailed("InstallationProxy handle was null.")
            }
            let instClient = LCInstallationProxyClientBox(rawInst)
            let progressBox = LCInstallProgressBox { _ in }

            try withExtendedLifetime(progressBox) {
                let ctx = Unmanaged.passUnretained(progressBox).toOpaque()
                let err = bundleID.withCString { bidPtr in
                    installation_proxy_uninstall_with_callback(
                        instClient.handle,
                        bidPtr,
                        nil,
                        lcInstallProgressTrampoline,
                        ctx
                    )
                }
                try Self.checkFFI(
                    err,
                    context: "installation_proxy_uninstall_with_callback",
                    mapAsInstallError: true
                )
            }
        }
        return tunnel.resolvedPort
    }

    func listInstalledUserApps(
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> ([[String: String]], UInt16) {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let apps: [[String: String]] = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.tunnelFailed("Tunnel session closed unexpectedly.")
            }
            var instPtr: OpaquePointer?
            try Self.checkFFI(
                installation_proxy_connect_rsd(adapter, handshake, &instPtr),
                context: "installation_proxy_connect_rsd"
            )
            guard let rawInst = instPtr else {
                throw LCSelfSignerError.tunnelFailed("InstallationProxy handle was null.")
            }
            let instClient = LCInstallationProxyClientBox(rawInst)

            var rawResult: UnsafeMutableRawPointer?
            var count: Int = 0
            try Self.checkFFI(
                "User".withCString { installation_proxy_get_apps(instClient.handle, $0, nil, 0, &rawResult, &count) },
                context: "installation_proxy_get_apps"
            )
            guard let rawResult, count > 0 else {
                return []
            }

            let plistArray = rawResult.assumingMemoryBound(to: plist_t?.self)
            defer { idevice_plist_array_free(plistArray, UInt(count)) }

            let keys = [
                "CFBundleIdentifier",
                "CFBundleDisplayName",
                "CFBundleName",
                "CFBundleShortVersionString",
                "CFBundleVersion",
                "Path",
                "ApplicationType",
                "SignerIdentity"
            ]

            var entries: [[String: String]] = []
            entries.reserveCapacity(count)
            for i in 0..<count {
                guard let appPlist = plistArray[i] else { continue }
                var dict: [String: String] = [:]
                for key in keys {
                    if let val = Self.plistStringValue(appPlist, key: key) {
                        dict[key] = val
                    }
                }
                if Self.plistNestedBoolValue(appPlist, dictKey: "Entitlements", boolKey: "get-task-allow") {
                    dict["GetTaskAllow"] = "1"
                }
                if !dict.isEmpty {
                    entries.append(dict)
                }
            }
            return entries
        }
        return (apps, tunnel.resolvedPort)
    }

    // MARK: - Cryptex1 Developer Disk Image (cryptexd over RSD)

    func queryMountedDDI(
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> (mounted: Bool, version: String?, resolvedPort: UInt16) {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let result: (Bool, String?) = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.ddiFailed("Tunnel session closed unexpectedly.")
            }
            var installedPtr: UnsafeMutablePointer<InstalledCryptexC>?
            try Self.checkFFI(
                cryptexd_installed_ddi(adapter, handshake, &installedPtr),
                context: "cryptexd_installed_ddi",
                mapAsDDIError: true
            )
            guard let installedPtr else {
                return (false, nil)
            }
            defer { cryptexd_free_installed_cryptex(installedPtr) }
            let version = installedPtr.pointee.version.map { String(cString: $0) }
            return (true, version)
        }
        return (result.0, result.1, tunnel.resolvedPort)
    }

    func installCryptex1DDI(
        restoreDirURL: URL,
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> (version: String?, resolvedPort: UInt16) {
        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let restorePath = restoreDirURL.path
        let version: String? = try await runBlockingFFI {
            defer { tunnel.close() }
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                throw LCSelfSignerError.ddiFailed("Tunnel session closed unexpectedly.")
            }

            var assetsPtr: OpaquePointer?
            try Self.checkFFI(
                restorePath.withCString { cryptex1_assets_load($0, &assetsPtr) },
                context: "cryptex1_assets_load",
                mapAsDDIError: true
            )
            guard let rawAssets = assetsPtr else {
                throw LCSelfSignerError.ddiFailed("Failed to load Cryptex1 Developer Disk Image assets.")
            }
            let assets = LCCryptex1AssetsBox(rawAssets)

            var installedPtr: UnsafeMutablePointer<InstalledCryptexC>?
            try Self.checkFFI(
                cryptexd_install_ddi(adapter, handshake, assets.handle, &installedPtr),
                context: "cryptexd_install_ddi",
                mapAsDDIError: true
            )
            guard let installedPtr else {
                return nil
            }
            defer { cryptexd_free_installed_cryptex(installedPtr) }
            return installedPtr.pointee.version.map { String(cString: $0) }
        }
        return (version, tunnel.resolvedPort)
    }

    // MARK: - Location Simulation (DVT RemoteServer + LocationSimulation)

    func setSimulatedLocation(
        latitude: Double,
        longitude: Double,
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> UInt16 {
        // Reuse existing live location simulation session if healthy.
        if let existing = activeLocationSession, existing.locationHandle != nil {
            do {
                try await runBlockingFFI {
                    guard let loc = existing.locationHandle else {
                        throw LCSelfSignerError.locationFailed("Location simulation handle is closed.")
                    }
                    try Self.checkFFI(
                        location_simulation_set(loc, latitude, longitude),
                        context: "location_simulation_set",
                        mapAsLocationError: true
                    )
                }
                return existing.resolvedPort
            } catch {
                // Reconnect fresh session below if existing tunnel dropped.
                let stale = activeLocationSession
                activeLocationSession = nil
                if let stale {
                    try? await runBlockingFFI { stale.close() }
                }
            }
        }

        let tunnel = try await openTunnel(rpPairingData: rpPairingData, cachedPort: cachedPort)
        let session: LCLocationSimulationSessionBox = try await runBlockingFFI {
            guard let adapter = tunnel.adapter, let handshake = tunnel.handshake else {
                tunnel.close()
                throw LCSelfSignerError.locationFailed("Tunnel session closed unexpectedly.")
            }

            var serverPtr: OpaquePointer?
            do {
                try Self.checkFFI(
                    remote_server_connect_rsd(adapter, handshake, &serverPtr),
                    context: "remote_server_connect_rsd",
                    mapAsLocationError: true
                )
            } catch {
                tunnel.close()
                throw error
            }
            guard let rawServer = serverPtr else {
                tunnel.close()
                throw LCSelfSignerError.locationFailed("DVT RemoteServer handle was null.")
            }
            let serverBox = LCRemoteServerBox(rawServer)

            var locPtr: OpaquePointer?
            do {
                try Self.checkFFI(
                    location_simulation_new(serverBox.handle, &locPtr),
                    context: "location_simulation_new",
                    mapAsLocationError: true
                )
            } catch {
                tunnel.close()
                throw error
            }
            guard let rawLoc = locPtr else {
                tunnel.close()
                throw LCSelfSignerError.locationFailed("LocationSimulation handle was null.")
            }

            let sessionBox = LCLocationSimulationSessionBox(
                locationHandle: rawLoc,
                remoteServerBox: serverBox,
                tunnelBox: tunnel
            )

            do {
                try Self.checkFFI(
                    location_simulation_set(sessionBox.locationHandle, latitude, longitude),
                    context: "location_simulation_set",
                    mapAsLocationError: true
                )
            } catch {
                sessionBox.close()
                throw error
            }
            return sessionBox
        }

        activeLocationSession = session
        return session.resolvedPort
    }

    func clearSimulatedLocation() async throws {
        guard let session = activeLocationSession else { return }
        activeLocationSession = nil
        try await runBlockingFFI {
            defer { session.close() }
            guard let loc = session.locationHandle else { return }
            try Self.checkFFI(
                location_simulation_clear(loc),
                context: "location_simulation_clear",
                mapAsLocationError: true
            )
        }
    }

    // MARK: - Plist Helpers

    private static func plistStringValue(_ node: plist_t, key: String) -> String? {
        guard let item = key.withCString({ plist_dict_get_item(node, $0) }) else {
            return nil
        }
        var rawStr: UnsafeMutablePointer<CChar>?
        plist_get_string_val(item, &rawStr)
        guard let rawStr else { return nil }
        defer { plist_mem_free(rawStr) }
        return String(cString: rawStr)
    }

    private static func plistNestedBoolValue(_ node: plist_t, dictKey: String, boolKey: String) -> Bool {
        guard let subDict = dictKey.withCString({ plist_dict_get_item(node, $0) }),
              let item = boolKey.withCString({ plist_dict_get_item(subDict, $0) }) else {
            return false
        }
        var boolVal: UInt8 = 0
        plist_get_bool_val(item, &boolVal)
        return boolVal != 0
    }
}
