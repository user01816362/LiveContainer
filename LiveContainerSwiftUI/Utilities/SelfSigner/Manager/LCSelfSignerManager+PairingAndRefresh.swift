//
//  LCSelfSignerManager+PairingAndRefresh.swift
//  LiveContainerSwiftUI
//
//  In-app pairing & pairing-file import/export orchestration,
//  and 2-phase app refresh, sideloading, and uninstallation workflows.
//

import Foundation
import UserNotifications

extension LCSelfSignerManager {

    // MARK: - Pairing & Loopback

    func startInAppPairing() async throws {
        guard !isSecondaryLiveContainer else {
            let error = LCSelfSignerError.securityPolicyBlocked(
                "Self-Signer device pairing is only available in primary LiveContainer."
            )
            handleOperationError(error)
            throw error
        }
        guard !isPairingInProgress else {
            let error = LCSelfSignerError.pairingFailed("Device pairing is already in progress.")
            handleOperationError(error)
            throw error
        }
        guard !isBusy else {
            let error = LCSelfSignerError.pairingFailed(
                "Wait for the current Self-Signer operation to finish before starting device pairing."
            )
            handleOperationError(error)
            throw error
        }
        guard !deviceToolsStatus.isSimulatingLocation else {
            let error = LCSelfSignerError.pairingFailed(
                "Stop active Location Simulation before starting device pairing so the loopback tunnel and PiP session do not conflict."
            )
            handleOperationError(error)
            throw error
        }

        isPairingInProgress = true
        livePairingPIN = nil
        lastError = nil

        LCSelfSignerPairingPiPController.shared.prepareForPairing()

        defer {
            isPairingInProgress = false
            livePairingPIN = nil
        }

        await requestNotificationPermissionBestEffort()

        do {
            let result = try await LCSelfSignerDeviceBridge.shared.startInAppPairing(
                hostName: "LiveContainer"
            ) { [weak self] pin in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.livePairingPIN = pin
                    LCSelfSignerPairingPiPController.shared.showPIN(pin)
                    self.postPairingPINNotification(pin: pin)
                }
            }

            guard LCSelfSignerKeychain.saveRPPairingData(result.rpPairingData) else {
                throw LCSelfSignerError.pairingFailed("Could not save pairing record to host Keychain.")
            }

            reloadPairingStatusFromKeychain()
            var updated = pairingStatus
            if let udid = result.udid, !udid.isEmpty {
                updated.deviceUDID = udid
            }
            if let name = result.deviceName, !name.isEmpty {
                updated.deviceName = name
            }
            if let model = result.deviceModel, !model.isEmpty {
                updated.deviceModel = model
            }
            updated.lastVerifiedAt = Date()
            pairingStatus = updated

            LCSelfSignerPairingPiPController.shared.showPairedSuccess()
            postPairingCompleteNotificationIfBackgrounded()

            startWireGuardIfNeeded()
            persistSnapshot()
            await refreshDiagnostics()
            lastNotice = "Device paired successfully\(updated.deviceName.map { " (\($0))" } ?? "")."
        } catch {
            LCSelfSignerPairingPiPController.shared.stopPiP()
            clearPairingPINNotifications()
            handleOperationError(error)
            throw error
        }
    }

    func cancelInAppPairing() async {
        await LCSelfSignerDeviceBridge.shared.cancelInAppPairing()
        LCSelfSignerPairingPiPController.shared.stopPiP()
        clearPairingPINNotifications()
        isPairingInProgress = false
        livePairingPIN = nil
    }

    /// Non-destructive pairing file importer: validates the file before persisting
    /// and NEVER deletes existing Keychain pairing data if parsing fails.
    func importPairingFile(from url: URL) throws -> LCPairingRecordKind {
        guard !isSecondaryLiveContainer else {
            throw LCSelfSignerError.securityPolicyBlocked(
                "Self-Signer pairing management is only available in primary LiveContainer."
            )
        }
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let rawData: Data
        do {
            rawData = try Data(contentsOf: url)
        } catch {
            throw LCSelfSignerError.pairingFailed("Could not read pairing file: \(error.localizedDescription)")
        }

        guard !rawData.isEmpty else {
            throw LCSelfSignerError.pairingFailed("The selected pairing file is empty.")
        }

        let extracted = try Self.classifyAndExtractPairingPayloads(
            data: rawData,
            fileExtension: url.pathExtension.lowercased()
        )

        if let rpPayload = extracted.rpPairingData {
            guard LCSelfSignerKeychain.saveRPPairingData(rpPayload) else {
                throw LCSelfSignerError.pairingFailed("Failed to store RemotePairing record in host Keychain.")
            }
        }
        if let ldPayload = extracted.lockdownData {
            guard LCSelfSignerKeychain.saveLockdownPairingData(ldPayload) else {
                throw LCSelfSignerError.pairingFailed("Failed to store Lockdown pairing record in host Keychain.")
            }
        }

        reloadPairingStatusFromKeychain()
        pairingStatus.lastVerifiedAt = Date()
        startWireGuardIfNeeded()
        persistSnapshot()
        lastError = nil
        lastNotice = "Imported pairing file (\(pairingStatus.recordKind.rawValue))."
        return pairingStatus.recordKind
    }

    func removePairingFiles() {
        LCSelfSignerKeychain.deleteRPPairingData()
        LCSelfSignerKeychain.deleteLockdownPairingData()

        var updated = pairingStatus
        updated.recordKind = .none
        updated.deviceUDID = nil
        updated.deviceName = nil
        updated.deviceModel = nil
        updated.lastVerifiedAt = nil
        updated.cachedRPPairingPort = nil
        pairingStatus = updated

        persistSnapshot()
        lastError = nil
        lastNotice = "Removed stored pairing files."
    }

    func exportLoopbackConfigFile() throws -> URL {
        try LCSelfSignerWireGuardServer.shared.exportLoopbackConfigFile()
    }

    // MARK: - Refresh & Sideloading

    func refreshSelf(
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> LCRefreshSummary {
        seedSelfLiveContainerRecordIfNeeded()
        guard let selfApp = sideloadedApps.first(where: \.isSelfLiveContainer) else {
            throw LCSelfSignerError.invalidIPA("LiveContainer self record is unavailable.")
        }
        return try await refreshRecords([selfApp], progress: progress)
    }

    func refreshAll(
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> LCRefreshSummary {
        seedSelfLiveContainerRecordIfNeeded()
        guard !sideloadedApps.isEmpty else {
            throw LCSelfSignerError.invalidIPA("No sideloaded apps are currently tracked.")
        }
        return try await refreshRecords(sideloadedApps, progress: progress)
    }

    func refreshApp(
        bundleID: String,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> LCRefreshSummary {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let app = sideloadedApps.first(where: {
            $0.signedBundleID.caseInsensitiveCompare(trimmed) == .orderedSame
                || $0.originalBundleID.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else {
            throw LCSelfSignerError.invalidIPA("No tracked sideloaded app matched '\(trimmed)'.")
        }
        return try await refreshRecords([app], progress: progress)
    }

    private func refreshRecords(
        _ targets: [LCSideloadedAppRecord],
        progress: (@Sendable (Double, String) -> Void)?
    ) async throws -> LCRefreshSummary {
        guard !isSecondaryLiveContainer else {
            let error = LCSelfSignerError.securityPolicyBlocked(
                "Self-Signer app refresh is only available in primary LiveContainer."
            )
            handleOperationError(error)
            throw error
        }
        guard !isPairingInProgress else {
            let error = LCSelfSignerError.tunnelFailed(
                "Device pairing is currently in progress. Finish or cancel pairing before refreshing apps."
            )
            handleOperationError(error)
            throw error
        }
        guard !isBusy else {
            let error = LCSelfSignerError.tunnelFailed(
                "Another Self-Signer operation is already in progress. Wait for it to finish before refreshing apps."
            )
            handleOperationError(error)
            throw error
        }
        guard var account = activeAccount else {
            throw LCSelfSignerError.notSignedIn
        }
        let (rpData, udid, deviceName, deviceModel) = try await requireRPPairingContext()

        beginBusy("Refreshing \(targets.count) app(s)…", progress: 0.02)
        lastError = nil

        let accountID = account.id
        let accountSnapshot = account
        let currentSettings = settings
        let cachedPort = pairingStatus.cachedRPPairingPort

        let refreshTask = Task { [weak weakSelf = self] in
            try await LCSelfSignerInstallService.shared.refreshApps(
                targets,
                account: accountSnapshot,
                settings: currentSettings,
                rpPairingData: rpData,
                cachedPort: cachedPort,
                deviceUDID: udid,
                deviceName: deviceName,
                deviceModel: deviceModel,
                onProgress: { frac, message in
                    progress?(frac, message)
                    _ = Task { @MainActor in
                        weakSelf?.updateBusy(message, progress: frac)
                    }
                },
                onBeforeSelfReinstall: { prospectiveApps in
                    await MainActor.run {
                        guard let self = weakSelf else { return }
                        self.mergeUpdatedApps(prospectiveApps)
                        if let idx = self.accounts.firstIndex(where: { $0.id == accountID }) {
                            self.accounts[idx].lastRefreshedAt = Date()
                        }
                        self.sanitizeLaunchDefaultsBeforeSelfReinstall()
                        self.persistSnapshot()
                        self.scheduleExpiryReminders()
                    }
                }
            )
        }

        let trackerTask = Task {
            await withTaskCancellationHandler {
                _ = await refreshTask.result
            } onCancel: {
                refreshTask.cancel()
            }
        }
        let opID = UUID()
        activeOperationID = opID
        activeOperationTask = trackerTask

        defer {
            if activeOperationID == opID {
                activeOperationID = nil
                activeOperationTask = nil
            }
            endBusy()
        }

        do {
            let result = try await withTaskCancellationHandler {
                try await refreshTask.value
            } onCancel: {
                refreshTask.cancel()
            }

            mergeUpdatedApps(result.updatedApps)
            account.activeCertificateSerial = result.updatedCertSerial
            account.activeCertificateExpiry = result.updatedCertExpiry
            account.lastRefreshedAt = Date()
            upsertAccount(account)

            if result.resolvedPort > 0 {
                pairingStatus.cachedRPPairingPort = result.resolvedPort
            }
            pairingStatus.lastVerifiedAt = Date()

            persistSnapshot()
            scheduleExpiryReminders()

            let refreshedCount = result.summary.refreshedBundleIDs.count
            let failedCount = result.summary.failedItems.count
            if failedCount == 0 {
                lastNotice = "Refreshed \(refreshedCount) app(s) successfully."
            } else {
                lastNotice = "Refreshed \(refreshedCount) app(s) with \(failedCount) failure(s)."
            }
            return result.summary
        } catch {
            handleOperationError(error)
            throw error
        }
    }

    func sideloadIPA(
        from url: URL,
        progress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> LCSideloadedAppRecord {
        guard !isSecondaryLiveContainer else {
            let error = LCSelfSignerError.securityPolicyBlocked(
                "Self-Signer sideloading is only available in primary LiveContainer."
            )
            handleOperationError(error)
            throw error
        }
        guard !isPairingInProgress else {
            let error = LCSelfSignerError.installationFailed(
                "Device pairing is currently in progress. Finish or cancel pairing before sideloading an IPA."
            )
            handleOperationError(error)
            throw error
        }
        guard !isBusy else {
            let error = LCSelfSignerError.installationFailed(
                "Another Self-Signer operation is already in progress. Wait for it to finish before sideloading an IPA."
            )
            handleOperationError(error)
            throw error
        }
        guard var account = activeAccount else {
            throw LCSelfSignerError.notSignedIn
        }
        let (rpData, udid, deviceName, deviceModel) = try await requireRPPairingContext()

        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        beginBusy("Sideloading \(url.lastPathComponent)…", progress: 0.02)
        lastError = nil
        defer { endBusy() }

        let accountID = account.id
        let currentSettings = settings
        let cachedPort = pairingStatus.cachedRPPairingPort
        let existingBundleIDs = Set(sideloadedApps.map(\.signedBundleID))

        do {
            let result = try await LCSelfSignerInstallService.shared.sideloadIPA(
                at: url,
                account: account,
                settings: currentSettings,
                rpPairingData: rpData,
                cachedPort: cachedPort,
                deviceUDID: udid,
                deviceName: deviceName,
                deviceModel: deviceModel,
                existingBundleIDs: existingBundleIDs,
                progress: { [weak self] frac, message in
                    progress?(frac, message)
                    Task { @MainActor [weak self] in
                        self?.updateBusy(message, progress: frac)
                    }
                },
                onBeforeSelfReinstall: { [weak self] record in
                    guard let self else { return }
                    self.upsertSideloadedApp(record)
                    if let idx = self.accounts.firstIndex(where: { $0.id == accountID }) {
                        self.accounts[idx].activeCertificateSerial = record.certificateSerial
                        self.accounts[idx].lastRefreshedAt = Date()
                    }
                    self.sanitizeLaunchDefaultsBeforeSelfReinstall()
                    self.persistSnapshot()
                    self.scheduleExpiryReminders()
                }
            )

            upsertSideloadedApp(result.record)
            account.activeCertificateSerial = result.updatedCertSerial
            account.activeCertificateExpiry = result.updatedCertExpiry
            account.lastRefreshedAt = Date()
            upsertAccount(account)

            if result.resolvedPort > 0 {
                pairingStatus.cachedRPPairingPort = result.resolvedPort
            }
            pairingStatus.lastVerifiedAt = Date()

            persistSnapshot()
            scheduleExpiryReminders()
            lastNotice = "Installed \(result.record.displayName) (\(result.record.signedBundleID))."
            return result.record
        } catch {
            handleOperationError(error)
            throw error
        }
    }

    func uninstallSideloadedApp(bundleID: String) async throws {
        guard !isSecondaryLiveContainer else {
            let error = LCSelfSignerError.securityPolicyBlocked(
                "Self-Signer app management is only available in primary LiveContainer."
            )
            handleOperationError(error)
            throw error
        }
        guard !isPairingInProgress else {
            let error = LCSelfSignerError.installationFailed(
                "Device pairing is currently in progress. Finish or cancel pairing before uninstalling an app."
            )
            handleOperationError(error)
            throw error
        }
        guard !isBusy else {
            let error = LCSelfSignerError.installationFailed(
                "Another Self-Signer operation is already in progress. Wait for it to finish before uninstalling an app."
            )
            handleOperationError(error)
            throw error
        }
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw LCSelfSignerError.invalidIPA("Bundle identifier is required.")
        }

        let currentHostBundleID = Bundle.main.bundleIdentifier
        if let matched = sideloadedApps.first(where: {
            $0.signedBundleID.caseInsensitiveCompare(trimmed) == .orderedSame
        }), matched.isSelfLiveContainer {
            throw LCSelfSignerError.securityPolicyBlocked(
                "Cannot uninstall the running LiveContainer host app from within itself."
            )
        }
        if let currentHostBundleID,
           currentHostBundleID.caseInsensitiveCompare(trimmed) == .orderedSame {
            throw LCSelfSignerError.securityPolicyBlocked(
                "Cannot uninstall the running LiveContainer host app from within itself."
            )
        }

        guard let rpData = LCSelfSignerKeychain.loadRPPairingData(), !rpData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }

        beginBusy("Uninstalling \(trimmed)…", progress: 0.30)
        lastError = nil
        defer { endBusy() }

        do {
            let resolvedPort = try await LCSelfSignerInstallService.shared.uninstallSideloadedApp(
                bundleID: trimmed,
                rpPairingData: rpData,
                cachedPort: pairingStatus.cachedRPPairingPort
            )
            if resolvedPort > 0 {
                pairingStatus.cachedRPPairingPort = resolvedPort
            }
            sideloadedApps.removeAll {
                $0.signedBundleID.caseInsensitiveCompare(trimmed) == .orderedSame
            }
            UNUserNotificationCenter.current().removePendingNotificationRequests(
                withIdentifiers: ["\(Self.expiryNotificationPrefix)\(trimmed)"]
            )
            persistSnapshot()
            lastNotice = "Uninstalled \(trimmed)."
        } catch {
            handleOperationError(error)
            throw error
        }
    }

    // MARK: - Pairing Payload Classification Helpers

    private struct ExtractedPairingPayloads {
        var rpPairingData: Data?
        var lockdownData: Data?
    }

    private static func classifyAndExtractPairingPayloads(
        data: Data,
        fileExtension: String
    ) throws -> ExtractedPairingPayloads {
        var parsedDict: [String: Any]?
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
            parsedDict = plist
        } else if let json = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
            parsedDict = json
        }

        guard let root = parsedDict else {
            throw LCSelfSignerError.pairingFailed(
                "Unrecognized pairing file format. Expected a valid .rppairing or .mobiledevicepairing plist/JSON file."
            )
        }

        // 1. Check for composite wrapper containers with nested RPPairing + Lockdown entries.
        let nestedRPValue = root["rppairing"] ?? root["rp_pairing"] ?? root["RPPairing"] ?? root["RemotePairing"]
        let nestedLDValue = root["lockdown"] ?? root["Lockdown"] ?? root["mobiledevicepairing"]

        if nestedRPValue != nil || nestedLDValue != nil {
            var result = ExtractedPairingPayloads()
            if let nestedRPValue {
                result.rpPairingData = serializeNestedPairingValue(nestedRPValue, preferJSON: true)
            }
            if let nestedLDValue {
                result.lockdownData = serializeNestedPairingValue(nestedLDValue, preferJSON: false)
            }
            if result.rpPairingData != nil || result.lockdownData != nil {
                return result
            }
        }

        // 2. Inspect top-level keys to classify RPPairing vs Lockdown vs Composite.
        let rpExclusiveSignals = [
            "public_key",
            "private_key",
            "remote_unlock_host_key",
            "client_key",
            "host_cert",
            "identifier",
            "alt_irk",
            "altIRK",
            "ed25519_key",
            "peer_public_key",
            "mac_address",
            "peer_info",
            "peerDeviceInfo"
        ]
        let lockdownSignals = [
            "HostID",
            "SystemBUID",
            "DeviceCertificate",
            "HostCertificate",
            "RootCertificate"
        ]

        let hasRPSignals = rpExclusiveSignals.contains { root[$0] != nil }
        let hasLockdownSignals = lockdownSignals.contains { root[$0] != nil }

        if hasRPSignals && hasLockdownSignals {
            return ExtractedPairingPayloads(rpPairingData: data, lockdownData: data)
        }
        if hasRPSignals {
            return ExtractedPairingPayloads(rpPairingData: data, lockdownData: nil)
        }
        if hasLockdownSignals {
            if fileExtension == "rppairing" {
                return ExtractedPairingPayloads(rpPairingData: data, lockdownData: data)
            }
            return ExtractedPairingPayloads(rpPairingData: nil, lockdownData: data)
        }

        throw LCSelfSignerError.pairingFailed(
            "The selected file does not contain valid RemotePairing or Lockdown pairing credentials."
        )
    }

    private static func serializeNestedPairingValue(_ value: Any, preferJSON: Bool) -> Data? {
        if let rawData = value as? Data, !rawData.isEmpty {
            return rawData
        }
        if let str = value as? String, !str.isEmpty {
            if let b64 = Data(base64Encoded: str), !b64.isEmpty {
                return b64
            }
            return Data(str.utf8)
        }
        if let dict = value as? [String: Any] {
            if preferJSON,
               JSONSerialization.isValidJSONObject(dict),
               let jsonData = try? JSONSerialization.data(withJSONObject: dict) {
                return jsonData
            }
            return try? PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        }
        return nil
    }
}
