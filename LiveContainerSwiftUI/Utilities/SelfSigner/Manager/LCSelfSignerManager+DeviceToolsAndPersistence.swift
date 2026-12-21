//
//  LCSelfSignerManager+DeviceToolsAndPersistence.swift
//  LiveContainerSwiftUI
//
//  Device Tools (Developer Disk Image + Location Simulation),
//  non-sensitive JSON store persistence, Keychain/self-record helpers,
//  and local notification scheduling.
//

import Foundation
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

extension LCSelfSignerManager {

    // MARK: - Device Tools (DDI & Location Simulation)

    func refreshDeviceToolsStatus() async {
        guard !isSecondaryLiveContainer else { return }
        let rpData = LCSelfSignerKeychain.loadRPPairingData()
        let status = await LCSelfSignerDeviceToolsService.shared.refreshStatus(
            rpPairingData: rpData,
            cachedPort: pairingStatus.cachedRPPairingPort
        )
        deviceToolsStatus = status
    }

    func mountDDI() async throws -> String {
        guard !isSecondaryLiveContainer else {
            let error = LCSelfSignerError.securityPolicyBlocked(
                "Developer Disk Image mounting is only available in primary LiveContainer."
            )
            handleOperationError(error)
            throw error
        }
        guard !isPairingInProgress else {
            let error = LCSelfSignerError.ddiFailed(
                "Device pairing is currently in progress. Finish or cancel pairing before mounting a Developer Disk Image."
            )
            handleOperationError(error)
            throw error
        }
        guard !isBusy else {
            let error = LCSelfSignerError.ddiFailed(
                "Another Self-Signer operation is already in progress. Wait for it to finish before mounting a Developer Disk Image."
            )
            handleOperationError(error)
            throw error
        }
        guard let rpData = LCSelfSignerKeychain.loadRPPairingData(), !rpData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }

        beginBusy("Mounting Developer Disk Image…", progress: 0.25)
        lastError = nil
        defer { endBusy() }

        do {
            let result = try await LCSelfSignerDeviceToolsService.shared.ensureAndMountDDI(
                rpPairingData: rpData,
                cachedPort: pairingStatus.cachedRPPairingPort
            ) { [weak self] message in
                Task { @MainActor [weak self] in
                    self?.updateBusy(message, progress: nil)
                }
            }

            if result.resolvedPort > 0 {
                pairingStatus.cachedRPPairingPort = result.resolvedPort
            }
            await refreshDeviceToolsStatus()
            persistSnapshot()

            let message = if let version = result.version, !version.isEmpty {
                "Developer Disk Image mounted (version \(version))."
            } else {
                "Developer Disk Image mounted."
            }
            let detail = if let version = result.version, !version.isEmpty {
                "Mounted Cryptex1 DDI (version \(version))"
            } else {
                "Mounted Cryptex1 DDI"
            }
            lastNotice = message
            activeResultBanner = LCResultBannerPayload(
                style: .success,
                title: "Developer Disk Image Mounted",
                detail: detail,
                autoDismissAfter: .seconds(4.5)
            )
            return message
        } catch {
            handleOperationError(error)
            if !(error is CancellationError) {
                activeResultBanner = LCResultBannerPayload(
                    style: .failure,
                    title: "DDI Mount Failed",
                    detail: LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription),
                    autoDismissAfter: nil
                )
            }
            throw error
        }
    }

    func updateAndRemountDDI() async {
        guard !isSecondaryLiveContainer else {
            let error = LCSelfSignerError.securityPolicyBlocked(
                "Developer Disk Image management is only available in primary LiveContainer."
            )
            handleOperationError(error)
            activeResultBanner = LCResultBannerPayload(
                style: .failure,
                title: "DDI Update Unavailable",
                detail: LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription),
                autoDismissAfter: nil
            )
            return
        }
        guard !isPairingInProgress else {
            let error = LCSelfSignerError.ddiFailed(
                "Device pairing is currently in progress. Finish or cancel pairing before updating the Developer Disk Image."
            )
            handleOperationError(error)
            activeResultBanner = LCResultBannerPayload(
                style: .failure,
                title: "DDI Update Unavailable",
                detail: LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription),
                autoDismissAfter: nil
            )
            return
        }
        guard !isBusy else {
            let error = LCSelfSignerError.ddiFailed(
                "Another Self-Signer operation is already in progress. Wait for it to finish before updating the Developer Disk Image."
            )
            handleOperationError(error)
            activeResultBanner = LCResultBannerPayload(
                style: .failure,
                title: "DDI Update Unavailable",
                detail: LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription),
                autoDismissAfter: nil
            )
            return
        }
        guard let rpData = LCSelfSignerKeychain.loadRPPairingData(), !rpData.isEmpty else {
            let error = LCSelfSignerError.missingPairingFile
            handleOperationError(error)
            activeResultBanner = LCResultBannerPayload(
                style: .failure,
                title: "DDI Update Failed",
                detail: LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription),
                autoDismissAfter: nil
            )
            return
        }

        beginBusy("Clearing cached Developer Disk Image…", progress: 0.15)
        lastError = nil
        defer { endBusy() }

        do {
            try await LCSelfSignerDeviceToolsService.shared.clearLocalDDICache()
            updateBusy("Downloading latest Cryptex1 Developer Disk Image…", progress: 0.35)

            let result = try await LCSelfSignerDeviceToolsService.shared.ensureAndMountDDI(
                rpPairingData: rpData,
                cachedPort: pairingStatus.cachedRPPairingPort
            ) { [weak self] message in
                Task { @MainActor [weak self] in
                    self?.updateBusy(message, progress: nil)
                }
            }

            if result.resolvedPort > 0 {
                pairingStatus.cachedRPPairingPort = result.resolvedPort
            }
            await refreshDeviceToolsStatus()
            persistSnapshot()

            let detail = if let version = result.version, !version.isEmpty {
                "Mounted latest Cryptex1 DDI (version \(version))"
            } else {
                "Mounted latest Cryptex1 DDI"
            }
            lastNotice = "\(detail)."
            activeResultBanner = LCResultBannerPayload(
                style: .success,
                title: "Developer Disk Image Updated",
                detail: detail,
                autoDismissAfter: .seconds(4.5)
            )
        } catch {
            handleOperationError(error)
            if !(error is CancellationError) {
                activeResultBanner = LCResultBannerPayload(
                    style: .failure,
                    title: "DDI Update Failed",
                    detail: LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription),
                    autoDismissAfter: nil
                )
            }
        }
    }

    func resolveRPPairingContextForLocation() async throws -> (rpData: Data, cachedPort: UInt16?) {
        bootstrapStateIfNeeded()
        reloadPairingStatusFromKeychain()
        guard let rpData = LCSelfSignerKeychain.loadRPPairingData(), !rpData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }
        return (rpData, pairingStatus.cachedRPPairingPort)
    }

    func setSimulatedLocation(
        latitude: Double,
        longitude: Double,
        label: String?,
        progress: (@Sendable (String) -> Void)? = nil
    ) async throws {
        guard !isSecondaryLiveContainer else {
            let error = LCSelfSignerError.securityPolicyBlocked(
                "Location Simulation is only available in primary LiveContainer."
            )
            handleOperationError(error)
            throw error
        }
        guard !isPairingInProgress else {
            let error = LCSelfSignerError.locationFailed(
                "Device pairing is currently in progress. Finish or cancel pairing before starting Location Simulation."
            )
            handleOperationError(error)
            throw error
        }
        guard !isBusy else {
            let error = LCSelfSignerError.locationFailed(
                "Another Self-Signer operation is already in progress. Wait for it to finish before updating Location Simulation."
            )
            handleOperationError(error)
            throw error
        }
        guard latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude),
              (-180.0...180.0).contains(longitude) else {
            throw LCSelfSignerError.locationFailed(
                "Coordinates out of range. Latitude must be -90...90 and longitude -180...180."
            )
        }
        guard let rpData = LCSelfSignerKeychain.loadRPPairingData(), !rpData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }

        beginBusy("Applying simulated location…", progress: 0.40)
        lastError = nil
        defer { endBusy() }

        do {
            let result = try await LCSelfSignerDeviceToolsService.shared.setLocation(
                latitude: latitude,
                longitude: longitude,
                label: label,
                rpPairingData: rpData,
                cachedPort: pairingStatus.cachedRPPairingPort,
                progress: { [weak self] message in
                    progress?(message)
                    Task { @MainActor [weak self] in
                        self?.updateBusy(message, progress: nil)
                    }
                }
            )
            deviceToolsStatus = result.status
            if result.resolvedPort > 0 {
                pairingStatus.cachedRPPairingPort = result.resolvedPort
            }
            persistSnapshot()
            let coordText = String(format: "%.4f, %.4f", latitude, longitude)
            let labelSuffix = label.flatMap { $0.isEmpty ? nil : " (\($0))" } ?? ""
            lastNotice = "Simulating location at \(coordText)\(labelSuffix)."
        } catch {
            handleOperationError(error)
            throw error
        }
    }

    func clearSimulatedLocation() async throws {
        guard !isSecondaryLiveContainer else {
            let error = LCSelfSignerError.securityPolicyBlocked(
                "Location Simulation is only available in primary LiveContainer."
            )
            handleOperationError(error)
            throw error
        }
        guard !isPairingInProgress else {
            let error = LCSelfSignerError.locationFailed(
                "Device pairing is currently in progress. Finish or cancel pairing before clearing Location Simulation."
            )
            handleOperationError(error)
            throw error
        }
        guard !isBusy else {
            let error = LCSelfSignerError.locationFailed(
                "Another Self-Signer operation is already in progress. Wait for it to finish before clearing Location Simulation."
            )
            handleOperationError(error)
            throw error
        }
        beginBusy("Clearing simulated location…", progress: 0.50)
        lastError = nil
        defer { endBusy() }

        do {
            let status = try await LCSelfSignerDeviceToolsService.shared.clearLocation()
            deviceToolsStatus = status
            lastNotice = "Cleared simulated location."
        } catch {
            handleOperationError(error)
            throw error
        }
    }

    // MARK: - Persistence (Non-Sensitive JSON Store)

    private static var storeFileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("SelfSigner", isDirectory: true)
            .appendingPathComponent("store.json")
    }

    internal func loadSnapshotFromDisk() {
        let url = Self.storeFileURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot: LCSelfSignerStoreSnapshot?
        if let isoDecoded = try? decoder.decode(LCSelfSignerStoreSnapshot.self, from: data) {
            snapshot = isoDecoded
        } else {
            snapshot = try? JSONDecoder().decode(LCSelfSignerStoreSnapshot.self, from: data)
        }

        guard let snapshot else { return }
        accounts = snapshot.accounts
        activeAccountID = snapshot.activeAccountID ?? snapshot.accounts.first?.id
        sideloadedApps = snapshot.sideloadedApps
        settings = snapshot.settings
        lastAnisetteSource = snapshot.settings.lastWorkingAnisetteURL
        pairingStatus.deviceUDID = snapshot.cachedDeviceUDID
        pairingStatus.deviceName = snapshot.cachedDeviceName
        pairingStatus.deviceModel = snapshot.cachedDeviceModel
        pairingStatus.cachedRPPairingPort = snapshot.cachedRPPairingPort
        pairingStatus.lastVerifiedAt = snapshot.lastPairingVerifiedAt
    }

    internal func persistSnapshot() {
        let snapshot = LCSelfSignerStoreSnapshot(
            schemaVersion: LCSelfSignerStoreSnapshot.currentSchemaVersion,
            accounts: accounts,
            activeAccountID: activeAccountID,
            sideloadedApps: sideloadedApps,
            settings: settings,
            cachedDeviceUDID: pairingStatus.deviceUDID,
            cachedDeviceName: pairingStatus.deviceName,
            cachedDeviceModel: pairingStatus.deviceModel,
            cachedRPPairingPort: pairingStatus.cachedRPPairingPort,
            lastPairingVerifiedAt: pairingStatus.lastVerifiedAt
        )

        let url = Self.storeFileURL
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(snapshot)
            try data.write(to: url, options: .atomic)
        } catch {
            // Avoid interrupting signing operations if non-critical metadata write fails.
        }
    }

    // MARK: - Keychain & Self-Record Helpers

    internal func reloadPairingStatusFromKeychain() {
        let rpData = LCSelfSignerKeychain.loadRPPairingData()
        let ldData = LCSelfSignerKeychain.loadLockdownPairingData()
        let inspected = LCSelfSignerDeviceBridge.shared.inspectPairingRecord(
            rpData: rpData,
            lockdownData: ldData
        )

        var updated = pairingStatus
        updated.recordKind = inspected.kind
        if let udid = inspected.udid, !udid.isEmpty {
            updated.deviceUDID = udid
        } else if inspected.kind == .none {
            updated.deviceUDID = nil
        }
        if let name = inspected.name, !name.isEmpty {
            updated.deviceName = name
        } else if inspected.kind == .none {
            updated.deviceName = nil
        }
        if let model = inspected.model, !model.isEmpty {
            updated.deviceModel = model
        } else if inspected.kind == .none {
            updated.deviceModel = nil
        }
        pairingStatus = updated
    }

    internal func seedSelfLiveContainerRecordIfNeeded() {
        guard let mainBundleID = Bundle.main.bundleIdentifier, !mainBundleID.isEmpty else {
            return
        }

        let info = Bundle.main.infoDictionary ?? [:]
        let displayName = (info["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (info["CFBundleName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? "LiveContainer"
        let version = (info["CFBundleShortVersionString"] as? String)
            ?? (info["CFBundleVersion"] as? String)
            ?? "1.0"
        let embeddedProfile = Self.parseEmbeddedMobileProvision(in: Bundle.main.bundleURL)
        let embeddedCertSerial = Bundle.main.executableURL.flatMap {
            LCSelfSignerBundleSigner.extractLeafCertificateSerial(fromExecutableAt: $0)
        } ?? ""
        let detectedTeamID = LCSharedUtils.teamIdentifier()
            ?? embeddedProfile?.teamID
            ?? activeAccount?.selectedTeamID
            ?? ""

        if let existingIdx = sideloadedApps.firstIndex(where: \.isSelfLiveContainer) {
            var existing = sideloadedApps[existingIdx]
            existing.version = version
            if existing.signedBundleID.isEmpty {
                existing.signedBundleID = mainBundleID
            }
            if existing.teamID.isEmpty && !detectedTeamID.isEmpty {
                existing.teamID = detectedTeamID
            }
            if existing.accountID.isEmpty, let accountID = activeAccount?.id {
                existing.accountID = accountID
            }
            if existing.certificateSerial.isEmpty && !embeddedCertSerial.isEmpty {
                existing.certificateSerial = embeddedCertSerial
            }
            if existing.extensions.isEmpty {
                existing.extensions = Self.discoverInstalledExtensions(in: Bundle.main.bundleURL, mainBundleID: mainBundleID)
            }
            sideloadedApps[existingIdx] = existing
            return
        }

        guard !detectedTeamID.isEmpty || embeddedProfile != nil else {
            return
        }

        let now = Date()
        let fallbackExpiry = embeddedProfile?.expirationDate ?? now.addingTimeInterval(7 * 86_400)
        let originalBundleID = Self.stripTeamSuffix(from: mainBundleID, teamID: detectedTeamID)
        let extensions = Self.discoverInstalledExtensions(in: Bundle.main.bundleURL, mainBundleID: mainBundleID)

        let record = LCSideloadedAppRecord(
            displayName: displayName,
            originalBundleID: originalBundleID,
            signedBundleID: mainBundleID,
            version: version,
            accountID: activeAccount?.id ?? "",
            teamID: detectedTeamID,
            certificateSerial: embeddedCertSerial,
            profileUUID: embeddedProfile?.uuid,
            extensions: extensions,
            isSelfLiveContainer: true,
            installedAt: now,
            lastRefreshedAt: now,
            expirationDate: fallbackExpiry,
            cachedIPAFileName: nil
        )
        sideloadedApps.insert(record, at: 0)
        persistSnapshot()
    }

    internal func bindUnassignedSelfRecord(to account: LCSignerAccountRecord) {
        guard let idx = sideloadedApps.firstIndex(where: \.isSelfLiveContainer) else { return }
        if sideloadedApps[idx].accountID.isEmpty {
            sideloadedApps[idx].accountID = account.id
        }
        if sideloadedApps[idx].teamID.isEmpty {
            sideloadedApps[idx].teamID = account.selectedTeamID
        }
    }

    internal func upsertAccount(_ account: LCSignerAccountRecord) {
        if let idx = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[idx] = account
        } else {
            accounts.append(account)
        }
    }

    internal func upsertSideloadedApp(_ record: LCSideloadedAppRecord) {
        if let idx = sideloadedApps.firstIndex(where: {
            $0.signedBundleID.caseInsensitiveCompare(record.signedBundleID) == .orderedSame
                || (record.isSelfLiveContainer && $0.isSelfLiveContainer)
        }) {
            sideloadedApps[idx] = record
        } else {
            sideloadedApps.append(record)
        }
    }

    internal func mergeUpdatedApps(_ updated: [LCSideloadedAppRecord]) {
        for app in updated {
            upsertSideloadedApp(app)
        }
    }

    internal func requireRPPairingContext() async throws -> (
        rpData: Data,
        udid: String,
        deviceName: String,
        deviceModel: String?
    ) {
        guard let rpData = LCSelfSignerKeychain.loadRPPairingData(), !rpData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }
        let inspectedRP = LCSelfSignerDeviceBridge.shared.inspectPairingRecord(rpData: rpData, lockdownData: nil)
        var inspectedLD: (kind: LCPairingRecordKind, udid: String?, name: String?, model: String?)?

        var resolvedUDID = [pairingStatus.deviceUDID, inspectedRP.udid]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })

        if resolvedUDID == nil,
           let ldData = LCSelfSignerKeychain.loadLockdownPairingData(),
           !ldData.isEmpty {
            let ld = LCSelfSignerDeviceBridge.shared.inspectPairingRecord(rpData: nil, lockdownData: ldData)
            inspectedLD = ld
            if let ldUDID = ld.udid?.trimmingCharacters(in: .whitespacesAndNewlines), !ldUDID.isEmpty {
                resolvedUDID = ldUDID
            }
        }

        if resolvedUDID == nil,
           let defaultsUDID = LCUtils.appGroupUserDefault.string(forKey: "LCDeviceUDID")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !defaultsUDID.isEmpty {
            resolvedUDID = defaultsUDID
        }

        if resolvedUDID == nil,
           let queriedUDID = try? await LCSelfSignerDeviceBridge.shared.queryDeviceUDID(rpPairingData: rpData) {
            let trimmed = queriedUDID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                resolvedUDID = trimmed
            }
        }

        guard let udid = resolvedUDID, !udid.isEmpty else {
            throw LCSelfSignerError.pairingFailed(
                "Device UDID could not be read from the pairing record. Re-pair this device or import a complete .rppairing file."
            )
        }

        if pairingStatus.deviceUDID != udid {
            pairingStatus.deviceUDID = udid
            persistSnapshot()
        }

        let deviceName = pairingStatus.deviceName ?? inspectedRP.name ?? inspectedLD?.name ?? "LiveContainer Device"
        let deviceModel = pairingStatus.deviceModel ?? inspectedRP.model ?? inspectedLD?.model
        return (rpData, udid, deviceName, deviceModel)
    }

    // MARK: - Self-Reinstall Defaults Sanitization & Offline Host Cert Auto-Sync

    internal func sanitizeLaunchDefaultsBeforeSelfReinstall() {
        let defaults = UserDefaults.standard
        let keysToClear = [
            "selected",
            "selectedContainer",
            "launchAppUrlScheme",
            "LCOpenSideStore",
            "SigningInProgress",
            "error"
        ]
        for key in keysToClear {
            defaults.removeObject(forKey: key)
        }
        defaults.synchronize()
    }

    internal func autoSyncHostCertificateFromLocalKeychainIfNeeded() {
        guard let account = activeAccount,
              settings.autoSyncJITLessCertificate,
              LCUtils.certificateData() == nil else {
            return
        }
        let candidateTeamIDs = [account.selectedTeamID] + account.teams.map(\.teamID)
        var seen = Set<String>()
        for teamID in candidateTeamIDs where !teamID.isEmpty && seen.insert(teamID).inserted {
            if let stored = LCSelfSignerKeychain.loadP12(accountID: account.id, teamID: teamID),
               !stored.data.isEmpty {
                _ = LCSelfSignerCertificateBridge.syncToLiveContainerHostKeychain(
                    p12Data: stored.data,
                    password: stored.password
                )
                return
            }
        }
    }

    // MARK: - Local Notifications (Expiry Reminders & Pairing PIN)

    @discardableResult
    internal func requestNotificationPermissionBestEffort() async -> Bool {
        let center = UNUserNotificationCenter.current()
        var current = await center.notificationSettings()
        if current.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            current = await center.notificationSettings()
        }
        return current.authorizationStatus == .authorized
            || current.authorizationStatus == .provisional
            || current.authorizationStatus == .ephemeral
    }

    private static func formatPairingPIN(_ pin: String) -> String {
        let digits = pin.filter(\.isNumber)
        if digits.count == 6 {
            return "\(digits.prefix(3)) \(digits.suffix(3))"
        }
        return pin.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    internal func postPairingPINNotification(pin: String) {
        #if canImport(UIKit)
        guard UIApplication.shared.applicationState == .background else { return }
        #endif

        let formattedPIN = Self.formatPairingPIN(pin)
        let content = UNMutableNotificationContent()
        content.title = "Pairing Code"
        content.subtitle = formattedPIN
        content.body = "Enter this code in Settings › Privacy & Security › Developer Mode."
        content.sound = .default
        content.interruptionLevel = .timeSensitive

        let request = UNNotificationRequest(
            identifier: Self.pairingPINNotificationID,
            content: content,
            trigger: nil
        )
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.pairingPINNotificationID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.pairingPINNotificationID])
        center.add(request)
    }

    internal func postPairingCompleteNotificationIfBackgrounded() {
        #if canImport(UIKit)
        let isForeground = UIApplication.shared.applicationState == .active
        #else
        let isForeground = true
        #endif

        if isForeground {
            clearPairingPINNotifications()
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "Device Paired"
        content.body = "Tap to return to LiveContainer."
        content.sound = .default
        content.interruptionLevel = .timeSensitive

        let request = UNNotificationRequest(
            identifier: Self.pairingPINNotificationID,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    internal func clearPairingPINNotifications() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.pairingPINNotificationID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.pairingPINNotificationID])
    }

    internal func scheduleExpiryReminders() {
        guard !isSecondaryLiveContainer else { return }
        let appsSnapshot = sideloadedApps
        let enabled = settings.autoRefreshRemindersEnabled
        let leadHours = max(1, min(168, settings.reminderLeadHours))

        Task {
            let center = UNUserNotificationCenter.current()
            let existing = await center.pendingNotificationRequests()
            let staleIDs = existing
                .map(\.identifier)
                .filter { $0.hasPrefix(Self.expiryNotificationPrefix) }
            if !staleIDs.isEmpty {
                center.removePendingNotificationRequests(withIdentifiers: staleIDs)
            }

            guard enabled, !appsSnapshot.isEmpty else { return }

            let notifSettings = await center.notificationSettings()
            if notifSettings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
            }

            let now = Date()
            let calendar = Calendar.current
            for app in appsSnapshot {
                let fireDate = app.expirationDate.addingTimeInterval(-Double(leadHours) * 3600.0)
                guard fireDate > now.addingTimeInterval(60) else { continue }

                let content = UNMutableNotificationContent()
                content.title = "\(app.displayName) Expiring Soon"
                content.body = "Open LiveContainer or run the Refresh shortcut to renew \(app.displayName) before it expires."
                content.sound = .default

                let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
                let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
                let request = UNNotificationRequest(
                    identifier: "\(Self.expiryNotificationPrefix)\(app.signedBundleID)",
                    content: content,
                    trigger: trigger
                )
                try? await center.add(request)
            }
        }
    }

    // MARK: - Embedded Profile & Extension Discovery Helpers

    private struct EmbeddedProfileInfo {
        let uuid: String?
        let teamID: String?
        let expirationDate: Date?
    }

    private static func parseEmbeddedMobileProvision(in bundleURL: URL) -> EmbeddedProfileInfo? {
        let provURL = bundleURL.appendingPathComponent("embedded.mobileprovision")
        guard let raw = try? Data(contentsOf: provURL), !raw.isEmpty else {
            return nil
        }

        let startMarker = Data("<?xml".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let startRange = raw.range(of: startMarker),
              let endRange = raw.range(of: endMarker, in: startRange.lowerBound..<raw.endIndex) else {
            return nil
        }

        let xmlData = raw.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard let dict = try? PropertyListSerialization.propertyList(from: xmlData, options: [], format: nil) as? [String: Any] else {
            return nil
        }

        let uuid = dict["UUID"] as? String
        let teamID = (dict["TeamIdentifier"] as? [String])?.first
        let expirationDate = dict["ExpirationDate"] as? Date
        return EmbeddedProfileInfo(uuid: uuid, teamID: teamID, expirationDate: expirationDate)
    }

    private static func discoverInstalledExtensions(
        in bundleURL: URL,
        mainBundleID: String
    ) -> [LCSignedExtensionRecord] {
        var records: [LCSignedExtensionRecord] = []
        for folderName in ["PlugIns", "Extensions"] {
            let extDir = bundleURL.appendingPathComponent(folderName, isDirectory: true)
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: extDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for entry in entries where entry.pathExtension.lowercased() == "appex" {
                let infoURL = entry.appendingPathComponent("Info.plist")
                guard let data = try? Data(contentsOf: infoURL),
                      let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                      let extBundleID = plist["CFBundleIdentifier"] as? String,
                      !extBundleID.isEmpty else {
                    continue
                }
                let relPath = "\(folderName)/\(entry.lastPathComponent)"
                let profileInfo = parseEmbeddedMobileProvision(in: entry)
                let suffix = extBundleID.hasPrefix(mainBundleID + ".")
                    ? String(extBundleID.dropFirst(mainBundleID.count + 1))
                    : entry.deletingPathExtension().lastPathComponent
                records.append(
                    LCSignedExtensionRecord(
                        relativePath: relPath,
                        originalBundleID: "com.kdt.livecontainer.\(suffix)",
                        signedBundleID: extBundleID,
                        profileUUID: profileInfo?.uuid
                    )
                )
            }
        }
        return records.sorted { $0.relativePath < $1.relativePath }
    }

    private static func stripTeamSuffix(from bundleID: String, teamID: String) -> String {
        guard !teamID.isEmpty else { return bundleID }
        let suffix = ".\(teamID)"
        if bundleID.hasSuffix(suffix) {
            return String(bundleID.dropLast(suffix.count))
        }
        return bundleID
    }
}
