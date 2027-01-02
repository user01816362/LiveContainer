//
//  LCSelfSignerInstallService.swift
//  LiveContainerSwiftUI
//
//  2-Phase VPN-Split orchestrator for sideloading, fast profile-only refreshing,
//  cert-rotation full re-signing, and uninstalling apps over local loopback.
//

import Foundation
import SideSign
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

actor LCSelfSignerInstallService {
    static let shared = LCSelfSignerInstallService()

    private init() {}

    // MARK: - Refresh Sideloaded Apps (2-Phase VPN-Split)

    func refreshApps(
        _ apps: [LCSideloadedAppRecord],
        account: LCSignerAccountRecord,
        settings: LCSelfSignerSettings,
        rpPairingData: Data,
        cachedPort: UInt16?,
        deviceUDID: String,
        deviceName: String,
        deviceModel: String? = nil,
        onProgress: (@Sendable (Double, String) -> Void)?,
        onBeforeSelfReinstall: (@Sendable ([LCSideloadedAppRecord]) async -> Void)?
    ) async throws -> (
        summary: LCRefreshSummary,
        updatedApps: [LCSideloadedAppRecord],
        updatedCertSerial: String,
        updatedCertExpiry: Date?,
        resolvedPort: UInt16
    ) {
        let startTime = Date()
        guard !rpPairingData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }

        let team = try Self.makePortalTeam(from: account)

        // ============================================================
        // PHASE 1: Apple Developer Portal (Normal Internet / Any VPN)
        // ============================================================
        onProgress?(0.05, "Authenticating with Apple Developer Portal…")
        let session = try await LCSelfSignerAuthService.shared.loadValidSession(
            accountID: account.id,
            settings: settings,
            appleID: account.appleID
        )

        onProgress?(0.12, "Verifying signing certificate…")
        let identity = try await LCSelfSignerPortalService.shared.ensureLocalSigningIdentity(
            account: account,
            team: team,
            session: session,
            forceRegenerate: false
        )

        var syncedJITLessCert = false
        if settings.autoSyncJITLessCertificate {
            let outcome = await MainActor.run {
                LCSelfSignerCertificateBridge.syncToLiveContainerHostKeychain(
                    p12Data: identity.p12Data,
                    password: identity.password
                )
            }
            syncedJITLessCert = outcome.synced
        }

        onProgress?(0.18, "Verifying device registration…")
        try await LCSelfSignerPortalService.shared.ensureDeviceRegistered(
            udid: deviceUDID,
            deviceName: deviceName,
            team: team,
            session: session,
            deviceModel: deviceModel
        )

        enum PreparedRefreshJob {
            case profileOnly(
                appIndex: Int,
                profileBlobs: [Data],
                mainProfile: SideSign.ProvisioningProfile,
                extensionProfiles: [String: SideSign.ProvisioningProfile],
                updatedExtensions: [LCSignedExtensionRecord]
            )
            case fullResign(
                appIndex: Int,
                signedIPAURL: URL,
                result: LCSignedBundleResult
            )
        }

        var workingApps = apps
        var preparedJobs: [PreparedRefreshJob] = []
        var failedItems: [String: String] = [:]
        var tempFilesToCleanup: [URL] = []
        defer {
            for tempURL in tempFilesToCleanup {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }

        let activeSerialNorm = Self.normalizedSerial(identity.serial)
        let totalCount = max(1, apps.count)

        for (index, app) in apps.enumerated() {
            let phase1Fraction = 0.20 + (0.40 * Double(index) / Double(totalCount))
            onProgress?(phase1Fraction, "Fetching provisioning profiles for \(app.displayName)…")

            do {
                let isLiveContainerApp = app.isSelfLiveContainer
                    || Self.isSecondaryLiveContainerBundleID(app.signedBundleID, teamID: team.identifier)
                    || app.originalBundleID.lowercased().contains("livecontainer")
                let appGroups = Self.appGroupsForApp(isLiveContainer: isLiveContainerApp, teamID: team.identifier)
                let mainProfile = try await LCSelfSignerPortalService.shared.ensureProvisioningProfile(
                    bundleID: app.signedBundleID,
                    appName: app.displayName,
                    appGroupIDs: appGroups,
                    team: team,
                    session: session,
                    deviceModel: deviceModel
                )

                var extensionProfilesByKey: [String: SideSign.ProvisioningProfile] = [:]
                var updatedExtensions: [LCSignedExtensionRecord] = []
                var profileBlobs: [Data] = [mainProfile.data]

                for ext in app.extensions {
                    let extProfile = try await LCSelfSignerPortalService.shared.ensureProvisioningProfile(
                        bundleID: ext.signedBundleID,
                        appName: "\(app.displayName) Extension",
                        appGroupIDs: appGroups,
                        team: team,
                        session: session,
                        deviceModel: deviceModel
                    )
                    extensionProfilesByKey[ext.relativePath] = extProfile
                    extensionProfilesByKey[ext.originalBundleID] = extProfile
                    extensionProfilesByKey[ext.signedBundleID] = extProfile
                    profileBlobs.append(extProfile.data)

                    var updatedExt = ext
                    updatedExt.profileUUID = extProfile.uuid.uuidString
                    updatedExtensions.append(updatedExt)
                }

                let certMatches = Self.normalizedSerial(app.certificateSerial) == activeSerialNorm
                let teamMatches = app.teamID.isEmpty
                    || app.teamID.localizedCaseInsensitiveCompare(team.identifier) == .orderedSame
                let hasExtensionOwnedProfiles = app.extensions.contains { ext in
                    guard let extUUID = ext.profileUUID, !extUUID.isEmpty,
                          let mainUUID = app.profileUUID else { return false }
                    return extUUID.localizedCaseInsensitiveCompare(mainUUID) != .orderedSame
                }
                let preFlightBlock = LCSelfSignerProfileRefreshPolicy.preFlightBlock(
                    installedVersion: app.version,
                    ipaVersion: nil,
                    isCustomized: false,
                    hasExtensionOwnedProfiles: hasExtensionOwnedProfiles
                )
                let canProfileOnly = settings.preferProfileOnlyRefresh && certMatches
                    && teamMatches && preFlightBlock == nil

                if canProfileOnly {
                    preparedJobs.append(
                        .profileOnly(
                            appIndex: index,
                            profileBlobs: profileBlobs,
                            mainProfile: mainProfile,
                            extensionProfiles: extensionProfilesByKey,
                            updatedExtensions: updatedExtensions
                        )
                    )
                } else {
                    let sourceIPAURL: URL
                    if let cachedIPAURL = Self.resolveCachedIPAURL(for: app) {
                        sourceIPAURL = cachedIPAURL
                    } else if app.isSelfLiveContainer {
                        onProgress?(phase1Fraction + 0.01, "Packaging installed \(app.displayName)…")
                        let tempBundledURL = try Self.packageRunningAppBundleAsTempIPA()
                        tempFilesToCleanup.append(tempBundledURL)
                        sourceIPAURL = tempBundledURL
                    } else {
                        failedItems[app.signedBundleID] = "Signing certificate changed and cached IPA is missing. Re-sideload the IPA to refresh."
                        continue
                    }

                    onProgress?(phase1Fraction + 0.02, "Re-signing \(app.displayName)…")
                    let tempSignedURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("lc-resign-\(UUID().uuidString).ipa")
                    tempFilesToCleanup.append(tempSignedURL)

                    let signedResult = try LCSelfSignerBundleSigner.signIPA(
                        at: sourceIPAURL,
                        outputIPAURL: tempSignedURL,
                        p12Data: identity.p12Data,
                        p12Password: identity.password,
                        teamID: team.identifier,
                        mainProfile: mainProfile,
                        extensionProfiles: extensionProfilesByKey,
                        targetMainBundleID: app.signedBundleID,
                        stripWatchApps: settings.stripWatchAppsOnSign,
                        appGroups: appGroups
                    )
                    preparedJobs.append(
                        .fullResign(
                            appIndex: index,
                            signedIPAURL: tempSignedURL,
                            result: signedResult
                        )
                    )
                }
            } catch {
                failedItems[app.signedBundleID] = LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                // A portal session expiry during Phase 1 must surface the sign-in
                // sheet, not disappear into per-app failedItems.
                if LCSelfSignerAuthService.isPortalExpiry(error)
                    || LCSelfSignerPortalService.isMaximumCertificatesError(error) {
                    await MainActor.run {
                        LCSelfSignerManager.shared.handleOperationError(error) {
                            _ = try? await LCSelfSignerManager.shared.refreshSelf()
                        }
                    }
                }
            }
        }

        // ============================================================
        // PHASE 2: Local Loopback Installation (WireGuard / LocalDevVPN)
        // ============================================================
        var currentPort = cachedPort ?? 0
        var refreshedBundleIDs: [String] = []
        var profileOnlyCount = 0
        var fullResignCount = 0

        if !preparedJobs.isEmpty {
            onProgress?(0.65, "Connecting to local device loopback…")
            try await ensureLoopbackReady()

            // Partition jobs: fast profile-only first, then non-self full re-signs, then self LiveContainer LAST.
            var profileOnlyJobs: [(Int, [Data], SideSign.ProvisioningProfile, [String: SideSign.ProvisioningProfile], [LCSignedExtensionRecord])] = []
            var nonSelfResignJobs: [(Int, URL, LCSignedBundleResult)] = []
            var selfResignJobs: [(Int, URL, LCSignedBundleResult)] = []

            let runningBundleID = Bundle.main.bundleIdentifier
            for job in preparedJobs {
                switch job {
                case .profileOnly(let idx, let blobs, let mainProfile, let extProfiles, let exts):
                    profileOnlyJobs.append((idx, blobs, mainProfile, extProfiles, exts))
                case .fullResign(let idx, let url, let result):
                    let isSelfApp: Bool
                    if let runningBundleID, !runningBundleID.isEmpty {
                        isSelfApp = runningBundleID.caseInsensitiveCompare(workingApps[idx].signedBundleID) == .orderedSame
                    } else {
                        isSelfApp = workingApps[idx].isSelfLiveContainer
                    }
                    if isSelfApp {
                        selfResignJobs.append((idx, url, result))
                    } else {
                        nonSelfResignJobs.append((idx, url, result))
                    }
                }
            }

            // The fast path needs the installed profiles to know a profile-only
            // refresh is safe. misagent_copy_all fails with "Socket (Kind(NotConnected))"
            // when the loopback tunnel drops the connection, and that used to abort
            // the whole refresh. It is only a gate: an unreadable list means every
            // app takes the full reinstall, which does not need the list.
            var installedProfilesByUUID: [String: SideSign.ProvisioningProfile] = [:]
            if !profileOnlyJobs.isEmpty {
                do {
                    let installedProfileResult = try await LCSelfSignerDeviceBridge.shared.copyInstalledProvisioningProfiles(
                        rpPairingData: rpPairingData,
                        cachedPort: currentPort == 0 ? nil : currentPort
                    )
                    currentPort = installedProfileResult.1
                    for data in installedProfileResult.0 {
                        guard let profile = try? SideSign.ProvisioningProfile(data: data) else { continue }
                        installedProfilesByUUID[profile.uuid.uuidString.uppercased()] = profile
                    }
                } catch {
                    onProgress?(0.66, "Couldn't read installed profiles. Refreshing with a full install…")
                }
            }
            let now = Date()

            let fallbackFullRefresh: (Int, String, SideSign.ProvisioningProfile, [String: SideSign.ProvisioningProfile], [LCSignedExtensionRecord], Double) async -> Void = { idx, reason, mainProfile, extProfiles, updatedExts, frac in
                let app = workingApps[idx]
                onProgress?(frac, "\(app.displayName) needs a full install (\(reason))…")
                do {
                    let sourceIPAURL: URL
                    if let cached = Self.resolveCachedIPAURL(for: app) {
                        sourceIPAURL = cached
                    } else if app.isSelfLiveContainer {
                        let url = try Self.packageRunningAppBundleAsTempIPA()
                        tempFilesToCleanup.append(url)
                        sourceIPAURL = url
                    } else {
                        throw LCSelfSignerError.signingFailed("Cached IPA is missing; re-sideload the IPA to refresh.")
                    }
                    let signedURL = FileManager.default.temporaryDirectory
                        .appendingPathComponent("lc-resign-\(UUID().uuidString).ipa")
                    tempFilesToCleanup.append(signedURL)
                    let isLiveContainerApp = app.isSelfLiveContainer
                        || Self.isSecondaryLiveContainerBundleID(app.signedBundleID, teamID: team.identifier)
                        || app.originalBundleID.lowercased().contains("livecontainer")
                    let appGroups = Self.appGroupsForApp(
                        isLiveContainer: isLiveContainerApp, teamID: team.identifier
                    )
                    let signed = try LCSelfSignerBundleSigner.signIPA(
                        at: sourceIPAURL,
                        outputIPAURL: signedURL,
                        p12Data: identity.p12Data,
                        p12Password: identity.password,
                        teamID: team.identifier,
                        mainProfile: mainProfile,
                        extensionProfiles: extProfiles,
                        targetMainBundleID: app.signedBundleID,
                        stripWatchApps: settings.stripWatchAppsOnSign,
                        appGroups: appGroups
                    )
                    if app.isSelfLiveContainer {
                        var prospective = workingApps[idx]
                        prospective.profileUUID = mainProfile.uuid.uuidString
                        prospective.extensions = updatedExts
                        prospective.lastRefreshedAt = Date()
                        prospective.expirationDate = mainProfile.expirationDate
                        prospective.certificateSerial = identity.serial
                        prospective.teamID = team.identifier
                        var snapshotBeforeSelf = workingApps
                        snapshotBeforeSelf[idx] = prospective
                        await onBeforeSelfReinstall?(snapshotBeforeSelf)
                    }
                    var beforeProxyUpgrade: (@Sendable () -> Void)?
                    if app.isSelfLiveContainer {
                        beforeProxyUpgrade = {
                            Task { @MainActor in
                                Self.beginGracefulSelfSuspendForUpgrade()
                            }
                        }
                    }
                    let resolvedPort = try await LCSelfSignerDeviceBridge.shared.sideloadIPA(
                        at: signedURL,
                        bundleID: signed.mainBundleID,
                        isUpgrade: true,
                        rpPairingData: rpPairingData,
                        cachedPort: currentPort == 0 ? nil : currentPort,
                        progress: { _, _ in },
                        onBeforeInstallProxyUpgrade: beforeProxyUpgrade
                    )
                    currentPort = resolvedPort
                    var updated = app
                    updated.profileUUID = mainProfile.uuid.uuidString
                    updated.extensions = updatedExts
                    updated.lastRefreshedAt = Date()
                    updated.expirationDate = mainProfile.expirationDate
                    updated.certificateSerial = identity.serial
                    updated.teamID = team.identifier
                    workingApps[idx] = updated
                    refreshedBundleIDs.append(updated.signedBundleID)
                    fullResignCount += 1
                } catch {
                    failedItems[app.signedBundleID] = LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                }
            }

            // 2a. Fast <5s profile-only refresh via misagent_install.
            var verifiedProfileUUIDs: Set<String> = []
            for (offset, item) in profileOnlyJobs.enumerated() {
                let (idx, blobs, mainProfile, extProfiles, updatedExts) = item
                let app = workingApps[idx]
                let frac = 0.70 + (0.12 * Double(offset) / Double(max(1, profileOnlyJobs.count)))
                var fallbackReason: String?
                if let old = installedProfilesByUUID[app.profileUUID?.uppercased() ?? ""] {
                    fallbackReason = LCSelfSignerProfileRefreshPolicy.replacementProblem(
                        old: old, new: mainProfile, udid: deviceUDID, now: now
                    )
                } else {
                    fallbackReason = "the installed profile couldn't be read"
                }
                if let fallbackReason {
                    await fallbackFullRefresh(idx, fallbackReason, mainProfile, extProfiles, updatedExts, frac)
                    continue
                }
                onProgress?(frac, "Installing fresh profile for \(app.displayName)…")
                do {
                    let (_, resolvedPort) = try await LCSelfSignerDeviceBridge.shared.installProvisioningProfiles(
                        blobs,
                        rpPairingData: rpPairingData,
                        cachedPort: currentPort == 0 ? nil : currentPort
                    )
                    currentPort = resolvedPort
                    verifiedProfileUUIDs.insert(mainProfile.uuid.uuidString.uppercased())
                    for ext in updatedExts {
                        if let extUUID = ext.profileUUID { verifiedProfileUUIDs.insert(extUUID.uppercased()) }
                    }

                    var updated = workingApps[idx]
                    updated.profileUUID = mainProfile.uuid.uuidString
                    updated.extensions = updatedExts
                    updated.lastRefreshedAt = Date()
                    updated.expirationDate = mainProfile.expirationDate
                    workingApps[idx] = updated
                    refreshedBundleIDs.append(updated.signedBundleID)
                    profileOnlyCount += 1
                } catch {
                    await fallbackFullRefresh(idx, LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription),
                                               mainProfile, extProfiles, updatedExts, frac)
                }
            }

            // Confirm the new profiles are actually on the device before reporting success.
            if !verifiedProfileUUIDs.isEmpty {
                do {
                    let after = try await LCSelfSignerDeviceBridge.shared.copyInstalledProvisioningProfiles(
                        rpPairingData: rpPairingData,
                        cachedPort: currentPort == 0 ? nil : currentPort
                    )
                    currentPort = after.1
                    let listed = Set(after.0.compactMap { try? SideSign.ProvisioningProfile(data: $0) }
                        .map { $0.uuid.uuidString.uppercased() })
                    let missing = verifiedProfileUUIDs.subtracting(listed)
                    if !missing.isEmpty {
                        for (offset, item) in profileOnlyJobs.enumerated() {
                            let (idx, _, mainProfile, extProfiles, updatedExts) = item
                            guard missing.contains(mainProfile.uuid.uuidString.uppercased()) else { continue }
                            profileOnlyCount = max(0, profileOnlyCount - 1)
                            refreshedBundleIDs.removeAll { $0 == workingApps[idx].signedBundleID }
                            let frac = 0.70 + (0.12 * Double(offset) / Double(max(1, profileOnlyJobs.count)))
                            await fallbackFullRefresh(idx, "the device doesn't list the new profile",
                                                       mainProfile, extProfiles, updatedExts, frac)
                        }
                    }
                } catch {
                    // Verification failure is non-fatal; misagent_install already succeeded.
                }
            }

            // 2b. Full re-sign installs for non-self apps.
            for (offset, item) in nonSelfResignJobs.enumerated() {
                let (idx, signedURL, result) = item
                let app = workingApps[idx]
                let frac = 0.82 + (0.10 * Double(offset) / Double(max(1, nonSelfResignJobs.count)))
                onProgress?(frac, "Reinstalling \(app.displayName)…")

                do {
                    let resolvedPort = try await LCSelfSignerDeviceBridge.shared.sideloadIPA(
                        at: signedURL,
                        bundleID: result.mainBundleID,
                        isUpgrade: true,
                        rpPairingData: rpPairingData,
                        cachedPort: currentPort == 0 ? nil : currentPort,
                        progress: { installProgress, message in
                            let scaled = frac + (0.08 * installProgress)
                            onProgress?(min(0.92, scaled), "\(app.displayName): \(message)")
                        }
                    )
                    currentPort = resolvedPort

                    var updated = workingApps[idx]
                    updated.version = result.version
                    updated.certificateSerial = identity.serial
                    updated.profileUUID = result.profileUUID
                    updated.extensions = result.extensions
                    updated.lastRefreshedAt = Date()
                    updated.expirationDate = result.expirationDate
                    workingApps[idx] = updated

                    refreshedBundleIDs.append(updated.signedBundleID)
                    fullResignCount += 1
                } catch {
                    failedItems[app.signedBundleID] = LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                }
            }

            // 2c. Self LiveContainer full re-sign LAST (flush ledger metadata BEFORE installd restarts us).
            for (idx, signedURL, result) in selfResignJobs {
                let app = workingApps[idx]
                onProgress?(0.93, "Saving state before reinstalling \(app.displayName)…")

                var prospective = workingApps[idx]
                prospective.version = result.version
                prospective.certificateSerial = identity.serial
                prospective.profileUUID = result.profileUUID
                prospective.extensions = result.extensions
                prospective.lastRefreshedAt = Date()
                prospective.expirationDate = result.expirationDate

                var snapshotBeforeSelf = workingApps
                snapshotBeforeSelf[idx] = prospective
                await onBeforeSelfReinstall?(snapshotBeforeSelf)

                do {
                    let resolvedPort = try await LCSelfSignerDeviceBridge.shared.sideloadIPA(
                        at: signedURL,
                        bundleID: result.mainBundleID,
                        isUpgrade: true,
                        rpPairingData: rpPairingData,
                        cachedPort: currentPort == 0 ? nil : currentPort,
                        progress: { installProgress, message in
                            let scaled = 0.94 + (0.05 * installProgress)
                            onProgress?(min(0.99, scaled), "\(app.displayName): \(message)")
                        },
                        onBeforeInstallProxyUpgrade: {
                            Task { @MainActor in
                                Self.beginGracefulSelfSuspendForUpgrade()
                            }
                        }
                    )
                    currentPort = resolvedPort
                    workingApps[idx] = prospective
                    refreshedBundleIDs.append(prospective.signedBundleID)
                    fullResignCount += 1
                } catch {
                    failedItems[app.signedBundleID] = LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                }
            }
        }

        onProgress?(1.0, "Refresh complete.")

        let duration = Date().timeIntervalSince(startTime)
        let summary = LCRefreshSummary(
            refreshedBundleIDs: refreshedBundleIDs,
            profileOnlyCount: profileOnlyCount,
            fullResignCount: fullResignCount,
            failedItems: failedItems,
            durationSeconds: duration,
            syncedJITLessCert: syncedJITLessCert
        )

        return (
            summary: summary,
            updatedApps: workingApps,
            updatedCertSerial: identity.serial,
            updatedCertExpiry: identity.expiry,
            resolvedPort: currentPort
        )
    }

    // MARK: - Sideload New / Upgraded IPA (2-Phase VPN-Split)

    func sideloadIPA(
        at sourceIPAURL: URL,
        account: LCSignerAccountRecord,
        settings: LCSelfSignerSettings,
        rpPairingData: Data,
        cachedPort: UInt16?,
        deviceUDID: String,
        deviceName: String,
        deviceModel: String? = nil,
        existingBundleIDs: Set<String> = [],
        peerHost: String? = nil,
        sessionOverride: LCPortalSession? = nil,
        progress: (@Sendable (Double, String) -> Void)?,
        onBeforeSelfReinstall: (@MainActor @Sendable (LCSideloadedAppRecord) -> Void)? = nil
    ) async throws -> (
        record: LCSideloadedAppRecord,
        updatedCertSerial: String,
        updatedCertExpiry: Date?,
        resolvedPort: UInt16
    ) {
        guard !rpPairingData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }

        let team = try Self.makePortalTeam(from: account)

        // ============================================================
        // PHASE 1: Inspect, Portal Provisioning & Local Signing
        // ============================================================
        progress?(0.04, "Inspecting IPA package…")
        let inspection = try LCSelfSignerBundleSigner.inspectIPA(at: sourceIPAURL)

        progress?(0.10, "Authenticating with Apple Developer Portal…")
        // A guest install already signed in and holds the session in memory.
        // There is no keychain entry to load.
        let session: LCPortalSession
        if let sessionOverride {
            session = sessionOverride
        } else {
            session = try await LCSelfSignerAuthService.shared.loadValidSession(
                accountID: account.id,
                settings: settings,
                appleID: account.appleID
            )
        }

        progress?(0.16, "Preparing signing certificate…")
        let identity = try await LCSelfSignerPortalService.shared.ensureLocalSigningIdentity(
            account: account,
            team: team,
            session: session,
            forceRegenerate: false
        )

        if peerHost == nil && settings.autoSyncJITLessCertificate {
            _ = await MainActor.run {
                LCSelfSignerCertificateBridge.syncToLiveContainerHostKeychain(
                    p12Data: identity.p12Data,
                    password: identity.password
                )
            }
        }

        progress?(0.22, "Ensuring device is registered…")
        try await LCSelfSignerPortalService.shared.ensureDeviceRegistered(
            udid: deviceUDID,
            deviceName: deviceName,
            team: team,
            session: session,
            deviceModel: deviceModel
        )

        let targetMainBundleID = Self.resolveTargetMainBundleID(
            originalBundleID: inspection.originalBundleID,
            teamID: team.identifier,
            isLiveContainer: inspection.isLiveContainer,
            reuseMainAppIDWhenPossible: settings.reuseMainAppIDWhenPossible
        )
        let appGroups = Self.appGroupsForApp(
            isLiveContainer: inspection.isLiveContainer,
            teamID: team.identifier,
            sourceExistingGroups: inspection.existingAppGroups
        )

        progress?(0.28, "Provisioning main App ID (\(targetMainBundleID))…")
        let mainProfile = try await LCSelfSignerPortalService.shared.ensureProvisioningProfile(
            bundleID: targetMainBundleID,
            appName: inspection.displayName,
            appGroupIDs: appGroups,
            team: team,
            session: session,
            deviceModel: deviceModel
        )

        var extensionProfiles: [String: SideSign.ProvisioningProfile] = [:]
        let extCount = max(1, inspection.extensionBundleIDs.count)
        for (extIdx, extInfo) in inspection.extensionBundleIDs.enumerated() {
            let frac = 0.34 + (0.14 * Double(extIdx) / Double(extCount))
            progress?(frac, "Provisioning extension \(extInfo.relativePath)…")

            let targetExtBundleID = Self.resolveTargetExtensionBundleID(
                originalMainID: inspection.originalBundleID,
                targetMainID: targetMainBundleID,
                originalExtID: extInfo.bundleID,
                relativePath: extInfo.relativePath
            )
            let extProfile = try await LCSelfSignerPortalService.shared.ensureProvisioningProfile(
                bundleID: targetExtBundleID,
                appName: "\(inspection.displayName) Extension",
                appGroupIDs: appGroups,
                team: team,
                session: session,
                deviceModel: deviceModel
            )
            extensionProfiles[extInfo.relativePath] = extProfile
            extensionProfiles[extInfo.bundleID] = extProfile
            extensionProfiles[targetExtBundleID] = extProfile
        }

        // Cache a copy of the original IPA for future cert-rotation re-signs.
        try Task.checkCancellation()
        let cachedIPAFileName = peerHost == nil ? try Self.cacheSourceIPA(at: sourceIPAURL, bundleID: targetMainBundleID) : nil

        progress?(0.54, "Signing \(inspection.displayName)…")
        let tempSignedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lc-sideload-\(UUID().uuidString).ipa")
        defer { try? FileManager.default.removeItem(at: tempSignedURL) }

        let signedResult = try LCSelfSignerBundleSigner.signIPA(
            at: sourceIPAURL,
            outputIPAURL: tempSignedURL,
            p12Data: identity.p12Data,
            p12Password: identity.password,
            teamID: team.identifier,
            mainProfile: mainProfile,
            extensionProfiles: extensionProfiles,
            targetMainBundleID: targetMainBundleID,
            stripWatchApps: settings.stripWatchAppsOnSign,
            appGroups: appGroups
        )

        // ============================================================
        // PHASE 2: Device installation
        // ============================================================
        try Task.checkCancellation()
        if peerHost == nil {
            progress?(0.68, "Activating local loopback tunnel…")
            try await ensureLoopbackReady()
        }

        let isSelfUpgrade = peerHost == nil && Bundle.main.bundleIdentifier.map {
            $0.caseInsensitiveCompare(targetMainBundleID) == .orderedSame
        } == true

        let now = Date()
        let record = LCSideloadedAppRecord(
            displayName: signedResult.displayName,
            originalBundleID: inspection.originalBundleID,
            signedBundleID: signedResult.mainBundleID,
            version: signedResult.version,
            accountID: account.id,
            teamID: team.identifier,
            certificateSerial: identity.serial,
            profileUUID: signedResult.profileUUID,
            extensions: signedResult.extensions,
            isSelfLiveContainer: isSelfUpgrade,
            installedAt: now,
            lastRefreshedAt: now,
            expirationDate: signedResult.expirationDate,
            cachedIPAFileName: cachedIPAFileName
        )

        let isTrackedExisting = existingBundleIDs.contains {
            $0.caseInsensitiveCompare(targetMainBundleID) == .orderedSame
        }
        let isUpgrade = isSelfUpgrade || isTrackedExisting

        if isSelfUpgrade, let onBeforeSelfReinstall {
            progress?(0.69, "Saving state before reinstalling \(signedResult.displayName)…")
            await onBeforeSelfReinstall(record)
        }

        let beforeUpgradeHook: (@Sendable () -> Void)? = isSelfUpgrade
            ? { @Sendable in
                _ = Task { @MainActor in
                    Self.beginGracefulSelfSuspendForUpgrade()
                }
            }
            : nil

        let resolvedPort = try await LCSelfSignerDeviceBridge.shared.sideloadIPA(
            at: tempSignedURL,
            bundleID: signedResult.mainBundleID,
            isUpgrade: isUpgrade,
            rpPairingData: rpPairingData,
            cachedPort: cachedPort,
            peerHost: peerHost,
            progress: { installFraction, statusText in
                let scaled = 0.70 + (0.29 * installFraction)
                progress?(min(0.99, scaled), statusText)
            },
            onBeforeInstallProxyUpgrade: beforeUpgradeHook
        )

        progress?(1.0, "Installed \(signedResult.displayName).")

        return (
            record: record,
            updatedCertSerial: identity.serial,
            updatedCertExpiry: identity.expiry,
            resolvedPort: resolvedPort
        )
    }

    // MARK: - Uninstall Sideloaded App

    func uninstallSideloadedApp(
        bundleID: String,
        rpPairingData: Data,
        cachedPort: UInt16?
    ) async throws -> UInt16 {
        guard !rpPairingData.isEmpty else {
            throw LCSelfSignerError.missingPairingFile
        }
        try await ensureLoopbackReady()
        return try await LCSelfSignerDeviceBridge.shared.uninstallApp(
            bundleID: bundleID,
            rpPairingData: rpPairingData,
            cachedPort: cachedPort
        )
    }

    // MARK: - Private Phase-2 Loopback Readiness

    private func ensureLoopbackReady() async throws {
        try await LCSelfSignerWireGuardServer.ensureLoopbackReady()
    }

    // MARK: - Private Helpers

    static func packageRunningAppBundleAsTempIPA() throws -> URL {
        let bundleURL = Bundle.main.bundleURL
        let rawName = bundleURL.lastPathComponent
        let appName = rawName.lowercased().hasSuffix(".app") ? rawName : "\(rawName).app"
        let tempIPAURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lc-self-source-\(UUID().uuidString).ipa")

        let mappings: [[String: Any]] = [
            [
                "sourcePath": bundleURL.path,
                "archivePrefix": "Payload/\(appName)",
                "excludedNames": [".DS_Store", "_CodeSignature"]
            ]
        ]
        if let zipError = LCCreateZipArchive(tempIPAURL.path, mappings) {
            try? FileManager.default.removeItem(at: tempIPAURL)
            throw LCSelfSignerError.signingFailed("Failed to package installed LiveContainer bundle: \(zipError)")
        }
        return tempIPAURL
    }

    private static func makePortalTeam(from account: LCSignerAccountRecord) throws -> SideSign.Team {
        guard let selected = account.selectedTeam else {
            throw LCSelfSignerError.missingTeam
        }
        let teamType: SideSign.TeamType
        switch selected.kind {
        case .free: teamType = .free
        case .individual: teamType = .individual
        case .organization: teamType = .organization
        case .unknown: teamType = .unknown
        }
        let portalAccount = SideSign.Account(
            appleID: account.appleID,
            identifier: account.dsid,
            firstName: account.displayName,
            lastName: ""
        )
        return SideSign.Team(
            identifier: selected.teamID,
            name: selected.name,
            type: teamType,
            account: portalAccount
        )
    }

    @MainActor
    private static func beginGracefulSelfSuspendForUpgrade() {
        #if canImport(UIKit)
        final class BackgroundTaskBox: @unchecked Sendable {
            var identifier: UIBackgroundTaskIdentifier = .invalid
        }
        let taskBox = BackgroundTaskBox()
        taskBox.identifier = UIApplication.shared.beginBackgroundTask(withName: "LCSelfReinstall") {
            Task { @MainActor in
                if taskBox.identifier != .invalid {
                    UIApplication.shared.endBackgroundTask(taskBox.identifier)
                    taskBox.identifier = .invalid
                }
            }
        }

        let content = UNMutableNotificationContent()
        content.title = "LiveContainer Update Installing"
        content.body = "iOS is finishing the update. Reopen LiveContainer in a few seconds."
        content.sound = .default
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1.5, repeats: false)
        let request = UNNotificationRequest(
            identifier: "lc.selfsigner.selfreinstall",
            content: content,
            trigger: trigger
        )
        UNUserNotificationCenter.current().add(request)

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            if UIApplication.shared.applicationState == .active {
                let suspendSelector = NSSelectorFromString("suspend")
                if UIApplication.shared.responds(to: suspendSelector) {
                    _ = UIApplication.shared.perform(suspendSelector)
                }
            }
            try? await Task.sleep(for: .seconds(25))
            if taskBox.identifier != .invalid {
                UIApplication.shared.endBackgroundTask(taskBox.identifier)
                taskBox.identifier = .invalid
            }
        }
        #endif
    }

    private static func isSecondaryLiveContainerBundleID(_ bundleID: String, teamID: String) -> Bool {
        var base = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let teamSuffix = ".\(teamID.lowercased())"
        if !teamID.isEmpty && base.hasSuffix(teamSuffix) {
            base = String(base.dropLast(teamSuffix.count))
        }
        if let range = base.range(of: "livecontainer", options: .backwards) {
            let after = base[range.upperBound...]
            if let first = after.first, first.isNumber {
                return true
            }
        }
        return false
    }

    private static func resolveTargetMainBundleID(
        originalBundleID: String,
        teamID: String,
        isLiveContainer: Bool,
        reuseMainAppIDWhenPossible: Bool
    ) -> String {
        let isSecondaryInstance = isSecondaryLiveContainerBundleID(originalBundleID, teamID: teamID)
        if isLiveContainer && !isSecondaryInstance && reuseMainAppIDWhenPossible,
           let runningBundleID = Bundle.main.bundleIdentifier,
           !runningBundleID.isEmpty {
            return runningBundleID
        }
        let suffix = ".\(teamID)"
        if originalBundleID.hasSuffix(suffix) {
            return originalBundleID
        }
        return "\(originalBundleID)\(suffix)"
    }

    private static func resolveTargetExtensionBundleID(
        originalMainID: String,
        targetMainID: String,
        originalExtID: String,
        relativePath: String
    ) -> String {
        if originalExtID.hasPrefix(originalMainID + ".") {
            let tail = String(originalExtID.dropFirst(originalMainID.count + 1))
            return "\(targetMainID).\(tail)"
        }
        let fallbackTail = (relativePath.split(separator: "/").last.map(String.init) ?? relativePath)
            .replacingOccurrences(of: ".appex", with: "")
        let rawTail = originalExtID.split(separator: ".").last.map(String.init) ?? fallbackTail
        let safeTail = rawTail.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return "\(targetMainID).\(safeTail.isEmpty ? "extension" : safeTail)"
    }

    private static func appGroupsForApp(
        isLiveContainer: Bool,
        teamID: String,
        sourceExistingGroups: [String] = []
    ) -> [String] {
        guard isLiveContainer else { return [] }

        var resolved: [String] = []
        var seen = Set<String>()

        func appendGroup(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.caseInsensitiveCompare("Unknown") != .orderedSame,
                  !trimmed.contains("*") else {
                return
            }
            let normalized = LCSelfSignerBundleSigner.resuffixKnownAppGroup(trimmed, teamID: teamID)
            guard !normalized.isEmpty, !normalized.contains("*") else { return }
            if seen.insert(normalized).inserted {
                resolved.append(normalized)
            }
        }

        // 1. Running host's active App Group ID and executable entitlements FIRST so installed apps/data are preserved.
        if let activeHostGroup = LCSharedUtils.appGroupID() {
            appendGroup(activeHostGroup)
        }
        if let hostExecutableURL = Bundle.main.executableURL {
            for hostGroup in LCSelfSignerBundleSigner.extractAppGroups(fromExecutableAt: hostExecutableURL) {
                appendGroup(hostGroup)
            }
        }

        // 2. Any known groups from the source IPA re-suffixed to teamID.
        for sourceGroup in sourceExistingGroups {
            let trimmed = sourceGroup.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("*") else { continue }
            let resuffixed = LCSelfSignerBundleSigner.resuffixKnownAppGroup(trimmed, teamID: teamID)
            if resuffixed != trimmed || trimmed.hasSuffix(".\(teamID)") {
                appendGroup(resuffixed)
            }
        }

        // 3. Default LiveContainer App Group as fallback/additional group.
        if !teamID.isEmpty {
            appendGroup("group.com.kdt.livecontainer.\(teamID)")
        }

        return resolved
    }

    private static var cachedIPAsDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("SelfSigner", isDirectory: true)
            .appendingPathComponent("CachedIPAs", isDirectory: true)
    }

    private static func cacheSourceIPA(at sourceURL: URL, bundleID: String) throws -> String {
        let fm = FileManager.default
        let dir = cachedIPAsDirectory
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let safeBase = bundleID
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        let fileName = "\(safeBase).ipa"
        let destURL = dir.appendingPathComponent(fileName)

        if sourceURL.standardizedFileURL != destURL.standardizedFileURL {
            if fm.fileExists(atPath: destURL.path) {
                try fm.removeItem(at: destURL)
            }
            try fm.copyItem(at: sourceURL, to: destURL)
        }
        return fileName
    }

    private static func resolveCachedIPAURL(for app: LCSideloadedAppRecord) -> URL? {
        guard let fileName = app.cachedIPAFileName, !fileName.isEmpty else {
            return nil
        }
        let url = cachedIPAsDirectory.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static func normalizedSerial(_ raw: String) -> String {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
            .drop { $0 == "0" }
        return stripped.isEmpty ? "0" : String(stripped)
    }
}
