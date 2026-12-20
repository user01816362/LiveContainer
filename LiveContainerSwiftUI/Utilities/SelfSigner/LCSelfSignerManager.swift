//
//  LCSelfSignerManager.swift
//  LiveContainerSwiftUI
//
//  Central @MainActor @Observable coordinator for LiveContainer SelfSigner:
//  accounts, certificates, App IDs, pairing, loopback diagnostics, 2-phase
//  sideload/refresh workflows, Device Tools (DDI + Location Simulation),
//  and local expiry reminder scheduling.
//

import Foundation
import Observation
import SideSign
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

@MainActor
@Observable
final class LCSelfSignerManager {
    static let shared = LCSelfSignerManager()

    enum HubSection: String, CaseIterable, Identifiable, Sendable {
        case overview
        case accounts
        case certificates
        case appIDs
        case pairing
        case locationSimulation
        case developerDiskImage

        var id: String { rawValue }
    }

    // MARK: - Observable State (Locked Contract)

    var isHubPresented: Bool = false
    var isSignInSheetPresented: Bool = false
    var prefilledSignInAppleID: String? = nil
    var activeHubSection: HubSection = .overview

    var accounts: [LCSignerAccountRecord] = []
    var activeAccountID: String?
    var certificates: [LCSignerCertificateRecord] = []
    var appIDs: [LCSignerAppIDRecord] = []
    var sideloadedApps: [LCSideloadedAppRecord] = []
    var settings: LCSelfSignerSettings = LCSelfSignerSettings()
    var pairingStatus: LCPairingStatus = LCPairingStatus()
    var deviceToolsStatus: LCDeviceToolsStatus = LCDeviceToolsStatus()

    var isBusy: Bool = false
    var busyMessage: String = ""
    var busyProgress: Double = 0
    var lastError: String?
    var lastNotice: String?
    var lastAnisetteSource: String?

    var pendingTwoFactorPrompt: LCTwoFactorPromptKind?
    var isPairingInProgress: Bool = false
    var livePairingPIN: String?

    // MARK: - Computed Properties

    var activeAccount: LCSignerAccountRecord? {
        if let activeAccountID,
           let matched = accounts.first(where: { $0.id == activeAccountID }) {
            return matched
        }
        return accounts.first
    }

    var health: LCSelfSignerHealth {
        guard let account = activeAccount else {
            return .unconfigured
        }
        let hasLocalCert = account.activeCertificateSerial != nil
            && LCSelfSignerKeychain.loadP12(accountID: account.id, teamID: account.selectedTeamID) != nil
        let hasUsableCert = hasLocalCert || hostCertificateSummary.present

        if sideloadedApps.contains(where: \.isExpired) || !hasUsableCert || lastError != nil {
            return .expiredOrError
        }
        if !expiringSoonApps.isEmpty
            || !pairingStatus.isPaired
            || !pairingStatus.loopbackActive
            || pairingStatus.wireGuardPortOccupiedByOtherApp
            || pairingStatus.isCellularOnly {
            return .attention
        }
        return .ready
    }

    var expiringSoonApps: [LCSideloadedAppRecord] {
        sideloadedApps
            .filter(\.isExpiringSoon)
            .sorted { $0.expirationDate < $1.expirationDate }
    }

    var hostCertificateSummary: (present: Bool, teamID: String?, expiresAt: Date?) {
        LCSelfSignerCertificateBridge.currentHostCertificateSummary()
    }

    private var isSecondaryLiveContainer: Bool {
        LCUtils.appUrlScheme()?.lowercased() != "livecontainer"
            || DataManager.shared.model.multiLCStatus == 2
    }

    var canRunDeviceTunnelOperation: Bool {
        !isSecondaryLiveContainer
            && pairingStatus.isPaired
            && !pairingStatus.isCellularOnly
            && !pairingStatus.wireGuardPortOccupiedByOtherApp
            && !isPairingInProgress
            && !isBusy
    }

    var deviceTunnelBlockingReason: String? {
        if isSecondaryLiveContainer {
            return "Self-Signer device operations are only available in primary LiveContainer."
        }
        if isPairingInProgress {
            return "Device pairing is currently in progress."
        }
        if isBusy {
            return busyMessage.isEmpty ? "Another Self-Signer operation is in progress." : busyMessage
        }
        if !pairingStatus.isPaired {
            return "Device is not paired yet. Pair this device or import an .rppairing file first."
        }
        if pairingStatus.isCellularOnly {
            return "Connect to Wi-Fi to use the local pairing tunnel (cellular-only blocks WireGuard loopback)."
        }
        if pairingStatus.wireGuardPortOccupiedByOtherApp {
            return "UDP port 51820 is already in use by another app. Close SideStore or SideInstaller and retry."
        }
        return nil
    }

    var hasMismatchedCertSerialForProfileOnlyRefresh: Bool {
        guard settings.preferProfileOnlyRefresh,
              let activeRawSerial = activeAccount?.activeCertificateSerial?.trimmingCharacters(in: .whitespacesAndNewlines),
              !activeRawSerial.isEmpty else {
            return false
        }
        let normalizedActiveSerial = Self.normalizedSerial(activeRawSerial)
        return sideloadedApps.contains { app in
            let appRawSerial = app.certificateSerial.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !appRawSerial.isEmpty else { return false }
            return Self.normalizedSerial(appRawSerial) != normalizedActiveSerial
        }
    }

    func validateCustomAnisetteURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        if trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return "Anisette server URL cannot contain spaces."
        }
        guard let components = URLComponents(string: trimmed) else {
            return "Enter a valid http:// or https:// Anisette server URL."
        }
        guard let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return "Anisette server URL must start with http:// or https://."
        }
        guard let host = components.host, !host.isEmpty else {
            return "Enter a valid Anisette server URL with a host."
        }
        return nil
    }

    // MARK: - Private Non-Observed State

    @ObservationIgnored private var isInitialized = false
    @ObservationIgnored private var pendingTwoFactorContinuation: CheckedContinuation<LCTwoFactorUserReply, Never>?
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var activeOperationTask: Task<Void, Never>?
    @ObservationIgnored private var activeOperationID: UUID?

    private static let expiryNotificationPrefix = "lc.selfsigner.expiry."
    private static let pairingPINNotificationID = "lc.selfsigner.pairing.pin"

    // MARK: - Initialization & Lifecycle

    private init() {
        guard !isSecondaryLiveContainer else { return }
        bootstrapStateIfNeeded()
        autoSyncHostCertificateFromLocalKeychainIfNeeded()
        registerLifecycleObservers()
        configureAnisetteCallback()
    }

    private func startWireGuardIfNeeded() {
        guard !isSecondaryLiveContainer, pairingStatus.isPaired else { return }
        _ = LCSelfSignerWireGuardServer.shared.start()
    }

    private func configureAnisetteCallback() {
        LCSelfSignerAuthService.shared.onAnisetteSuccess = { [weak self] sourceLabel, serverURL in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastAnisetteSource = sourceLabel
                if let serverURL, !serverURL.isEmpty, self.settings.lastWorkingAnisetteURL != serverURL {
                    self.settings.lastWorkingAnisetteURL = serverURL
                    self.persistSnapshot()
                }
            }
        }
    }

    private func bootstrapStateIfNeeded() {
        guard !isSecondaryLiveContainer else { return }
        guard !isInitialized else { return }
        loadSnapshotFromDisk()
        reloadPairingStatusFromKeychain()
        seedSelfLiveContainerRecordIfNeeded()
        isInitialized = true
    }

    private func registerLifecycleObservers() {
        #if canImport(UIKit)
        let center = NotificationCenter.default
        let activeObserver = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleAppDidBecomeActive()
            }
        }
        let backgroundObserver = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppDidEnterBackground()
            }
        }
        lifecycleObservers = [activeObserver, backgroundObserver]
        #endif
    }

    func ensureInitializedForBackgroundIntent() async {
        guard !isSecondaryLiveContainer else { return }
        bootstrapStateIfNeeded()
        reloadPairingStatusFromKeychain()
        seedSelfLiveContainerRecordIfNeeded()
        startWireGuardIfNeeded()
        await refreshDiagnostics()
    }

    func handleAppDidBecomeActive() async {
        guard !isSecondaryLiveContainer else { return }
        bootstrapStateIfNeeded()
        autoSyncHostCertificateFromLocalKeychainIfNeeded()
        reloadPairingStatusFromKeychain()
        if !isPairingInProgress {
            clearPairingPINNotifications()
            LCSelfSignerPairingPiPController.shared.stopPiP()
        }
        startWireGuardIfNeeded()
        await refreshDiagnostics()
    }

    private var hasActiveBuiltInJITSession: Bool {
        if LCBuiltInJITService.shared.isBusy { return true }
        switch LCBuiltInJITService.shared.state {
        case .connecting, .attaching, .active:
            return true
        case .idle, .failed:
            return false
        }
    }

    func handleAppDidEnterBackground() {
        guard !isSecondaryLiveContainer else { return }
        let hasActiveSession = isBusy
            || isPairingInProgress
            || deviceToolsStatus.isSimulatingLocation
            || hasActiveBuiltInJITSession
        LCSelfSignerWireGuardServer.shared.stopIfIdle(hasActiveSession: hasActiveSession)
    }

    func cancelActiveRefreshAndStopLoopback() async {
        activeOperationTask?.cancel()
        activeOperationTask = nil
        activeOperationID = nil
        endBusy()
        if !isPairingInProgress && !deviceToolsStatus.isSimulatingLocation && !hasActiveBuiltInJITSession {
            LCSelfSignerWireGuardServer.shared.stop()
        }
    }

    // MARK: - Deep-Link Dispatch

    func handleDeepLinkURL(_ url: URL) {
        guard !isSecondaryLiveContainer else { return }
        bootstrapStateIfNeeded()
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            activeHubSection = .overview
            isHubPresented = true
            return
        }

        let queryItems = components.queryItems ?? []
        let action = queryItems
            .first(where: { $0.name.lowercased() == "action" })?
            .value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        switch action {
        case "refresh-self":
            activeHubSection = .overview
            isHubPresented = true
            guard !isBusy, !isPairingInProgress else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.refreshSelf()
                } catch is CancellationError {
                    return
                } catch {
                    // Error state and session-expired sign-in prompt are handled in refreshRecords.
                }
            }

        case "refresh-all":
            activeHubSection = .overview
            isHubPresented = true
            guard !isBusy, !isPairingInProgress else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    _ = try await self.refreshAll()
                } catch is CancellationError {
                    return
                } catch {
                    // Error state and session-expired sign-in prompt are handled in refreshRecords.
                }
            }

        case "set-location":
            activeHubSection = .locationSimulation
            isHubPresented = true
            let latStr = queryItems.first(where: {
                let name = $0.name.lowercased()
                return name == "lat" || name == "latitude"
            })?.value
            let lonStr = queryItems.first(where: {
                let name = $0.name.lowercased()
                return name == "lon" || name == "lng" || name == "longitude"
            })?.value
            let label = queryItems.first(where: { $0.name.lowercased() == "label" })?.value?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLabel = (label?.isEmpty == false) ? label : nil

            guard let latStr, let lonStr,
                  let latitude = Double(latStr),
                  let longitude = Double(lonStr) else {
                lastError = LCSelfSignerError.locationFailed("Invalid latitude or longitude in SelfSigner URL.").localizedDescription
                return
            }

            guard !isBusy, !isPairingInProgress else { return }
            activeOperationTask?.cancel()
            let opID = UUID()
            activeOperationID = opID
            activeOperationTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeOperationID == opID {
                        self.activeOperationID = nil
                        self.activeOperationTask = nil
                    }
                }
                do {
                    try await self.setSimulatedLocation(
                        latitude: latitude,
                        longitude: longitude,
                        label: resolvedLabel
                    )
                } catch is CancellationError {
                    return
                } catch {
                    // Error state already recorded by setSimulatedLocation.
                }
            }

        case "clear-location":
            activeHubSection = .locationSimulation
            isHubPresented = true
            guard !isBusy, !isPairingInProgress else { return }
            activeOperationTask?.cancel()
            let opID = UUID()
            activeOperationID = opID
            activeOperationTask = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.activeOperationID == opID {
                        self.activeOperationID = nil
                        self.activeOperationTask = nil
                    }
                }
                do {
                    try await self.clearSimulatedLocation()
                } catch is CancellationError {
                    return
                } catch {
                    // Error state already recorded by clearSimulatedLocation.
                }
            }

        default:
            activeHubSection = .overview
            isHubPresented = true
        }
    }

    // MARK: - Diagnostics

    func refreshDiagnostics() async {
        guard !isSecondaryLiveContainer else { return }
        reloadPairingStatusFromKeychain()

        let netState = LCSelfSignerWireGuardServer.shared.currentNetworkState()
        let probe = await LCSelfSignerWireGuardServer.shared.probeLoopback(timeout: 1.5)

        var updated = pairingStatus
        updated.loopbackActive = probe.active
        updated.loopbackBackend = probe.backend
        updated.wireGuardPortOccupiedByOtherApp = LCSelfSignerWireGuardServer.shared.isPortOccupiedByOtherApp
        updated.isOnWiFi = netState.isOnWiFi
        updated.isCellularOnly = netState.isCellularOnly
        updated.developerModeEnabled = netState.developerModeEnabled
        pairingStatus = updated
    }

    // MARK: - Authentication & Accounts

    func signIn(appleID: String, password: String) async throws {
        beginBusy("Signing in to Apple Account…", progress: 0.15)
        lastError = nil
        pendingTwoFactorPrompt = nil

        defer {
            cancelPendingTwoFactorIfNeeded()
            endBusy()
        }

        do {
            let currentSettings = settings
            let authResult = try await LCSelfSignerAuthService.shared.signIn(
                appleID: appleID,
                password: password,
                settings: currentSettings,
                twoFactorHandler: { [weak self] prompt in
                    guard let self else { return .cancel }
                    return await self.requestTwoFactorReply(for: prompt)
                }
            )

            var signedInAccount = authResult.account
            if let existing = accounts.first(where: { $0.id == signedInAccount.id }) {
                if signedInAccount.teams.contains(where: { $0.teamID == existing.selectedTeamID }) {
                    signedInAccount.selectedTeamID = existing.selectedTeamID
                }
                signedInAccount.lastRefreshedAt = existing.lastRefreshedAt
            }

            upsertAccount(signedInAccount)
            activeAccountID = signedInAccount.id

            updateBusy("Preparing signing certificate…", progress: 0.60)
            let team = try Self.makePortalTeam(from: signedInAccount)
            let identity = try await LCSelfSignerPortalService.shared.ensureLocalSigningIdentity(
                account: signedInAccount,
                team: team,
                session: authResult.session,
                forceRegenerate: false
            )

            signedInAccount.activeCertificateSerial = identity.serial
            signedInAccount.activeCertificateName = identity.name
            signedInAccount.activeCertificateExpiry = identity.expiry
            upsertAccount(signedInAccount)

            var syncNote = ""
            if settings.autoSyncJITLessCertificate {
                updateBusy("Syncing signing certificate to LiveContainer…", progress: 0.80)
                let outcome = LCSelfSignerCertificateBridge.syncToLiveContainerHostKeychain(
                    p12Data: identity.p12Data,
                    password: identity.password
                )
                if outcome.synced {
                    syncNote = " Host signing certificate synced."
                }
            }

            bindUnassignedSelfRecord(to: signedInAccount)
            persistSnapshot()

            updateBusy("Loading certificates and App IDs…", progress: 0.90)
            if let fetchedCerts = try? await LCSelfSignerPortalService.shared.fetchCertificates(
                team: team,
                session: authResult.session,
                accountID: signedInAccount.id
            ) {
                certificates = fetchedCerts
            }
            if let fetchedAppIDs = try? await LCSelfSignerPortalService.shared.fetchAppIDs(
                team: team,
                session: authResult.session
            ) {
                appIDs = fetchedAppIDs
            }

            scheduleExpiryReminders()
            lastNotice = "Signed in as \(signedInAccount.appleID).\(syncNote)"
            prefilledSignInAppleID = nil
            isSignInSheetPresented = false
        } catch {
            handleOperationError(error)
            throw error
        }
    }

    func submitTwoFactorReply(_ reply: LCTwoFactorUserReply) {
        pendingTwoFactorPrompt = nil
        guard let continuation = pendingTwoFactorContinuation else { return }
        pendingTwoFactorContinuation = nil
        continuation.resume(returning: reply)
    }

    func switchAccount(id: String) {
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let target = accounts.first(where: {
            $0.id.lowercased() == normalized || $0.appleID.lowercased() == normalized
        }) else {
            lastError = LCSelfSignerError.accountNotFound(id).localizedDescription
            return
        }
        activeAccountID = target.id
        certificates = []
        appIDs = []
        lastError = nil
        lastNotice = "Switched active account to \(target.appleID)."
        persistSnapshot()
    }

    func selectTeam(teamID: String, forAccountID accountID: String? = nil) {
        let trimmedTeam = teamID.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAccountID = accountID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? activeAccountID
        guard let idx = accounts.firstIndex(where: { account in
            if let resolvedAccountID, !resolvedAccountID.isEmpty {
                return account.id.caseInsensitiveCompare(resolvedAccountID) == .orderedSame
                    || account.appleID.caseInsensitiveCompare(resolvedAccountID) == .orderedSame
            }
            return true
        }) else {
            lastError = LCSelfSignerError.notSignedIn.localizedDescription
            return
        }

        guard let team = accounts[idx].teams.first(where: {
            $0.teamID.caseInsensitiveCompare(trimmedTeam) == .orderedSame
        }) else {
            lastError = "Team '\(trimmedTeam)' is not available on account \(accounts[idx].appleID)."
            return
        }

        accounts[idx].selectedTeamID = team.teamID
        if accounts[idx].id == activeAccount?.id {
            certificates = []
            appIDs = []
        }
        lastError = nil
        lastNotice = "Selected team \(team.name) (\(team.teamID))."
        persistSnapshot()
    }

    func removeAccount(id: String) {
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let idx = accounts.firstIndex(where: {
            $0.id.lowercased() == normalized || $0.appleID.lowercased() == normalized
        }) else {
            return
        }
        let removed = accounts.remove(at: idx)
        LCSelfSignerKeychain.deleteAllSecrets(
            forAccountID: removed.id,
            teamIDs: removed.teams.map(\.teamID)
        )

        if activeAccountID == removed.id {
            activeAccountID = accounts.first?.id
            certificates = []
            appIDs = []
        }
        lastError = nil
        lastNotice = "Removed account \(removed.appleID)."
        persistSnapshot()
    }

    func updateSettings(_ mutate: (inout LCSelfSignerSettings) -> Void) {
        var copy = settings
        mutate(&copy)
        copy.reminderLeadHours = max(1, min(168, copy.reminderLeadHours))
        settings = copy
        persistSnapshot()
        scheduleExpiryReminders()
    }

    // MARK: - Portal Metadata & Certificates

    func reloadPortalMetadata() async throws {
        guard let account = activeAccount else {
            throw LCSelfSignerError.notSignedIn
        }
        let team = try Self.makePortalTeam(from: account)

        beginBusy("Refreshing Apple Developer Portal metadata…", progress: 0.25)
        lastError = nil
        defer { endBusy() }

        do {
            let session = try await LCSelfSignerAuthService.shared.loadValidSession(
                accountID: account.id,
                settings: settings,
                appleID: account.appleID
            )

            updateBusy("Fetching certificates…", progress: 0.55)
            let fetchedCerts = try await LCSelfSignerPortalService.shared.fetchCertificates(
                team: team,
                session: session,
                accountID: account.id
            )

            updateBusy("Fetching App IDs…", progress: 0.80)
            let fetchedAppIDs = try await LCSelfSignerPortalService.shared.fetchAppIDs(
                team: team,
                session: session
            )

            certificates = fetchedCerts
            appIDs = fetchedAppIDs

            if let localCert = fetchedCerts.first(where: \.isLocalKeyAvailable),
               let idx = accounts.firstIndex(where: { $0.id == account.id }) {
                accounts[idx].activeCertificateSerial = localCert.serialNumber
                accounts[idx].activeCertificateName = localCert.name
                accounts[idx].activeCertificateExpiry = localCert.expirationDate
            }

            persistSnapshot()
            lastNotice = "Loaded \(fetchedCerts.count) certificate(s) and \(fetchedAppIDs.count) App ID(s)."
        } catch {
            handleOperationError(error)
            throw error
        }
    }

    func syncJITLessCertificateNow(forceRegenerate: Bool = false) async throws -> String {
        guard var account = activeAccount else {
            throw LCSelfSignerError.notSignedIn
        }
        let team = try Self.makePortalTeam(from: account)

        beginBusy(
            forceRegenerate ? "Regenerating signing certificate…" : "Syncing signing certificate…",
            progress: 0.25
        )
        lastError = nil
        defer { endBusy() }

        do {
            let session = try await LCSelfSignerAuthService.shared.loadValidSession(
                accountID: account.id,
                settings: settings,
                appleID: account.appleID
            )

            updateBusy("Ensuring local development certificate…", progress: 0.55)
            let identity = try await LCSelfSignerPortalService.shared.ensureLocalSigningIdentity(
                account: account,
                team: team,
                session: session,
                forceRegenerate: forceRegenerate
            )

            updateBusy("Syncing PKCS#12 to LiveContainer host Keychain…", progress: 0.85)
            let outcome = LCSelfSignerCertificateBridge.syncToLiveContainerHostKeychain(
                p12Data: identity.p12Data,
                password: identity.password
            )
            guard outcome.synced else {
                throw LCSelfSignerError.signingFailed(outcome.message)
            }

            account.activeCertificateSerial = identity.serial
            account.activeCertificateName = identity.name
            account.activeCertificateExpiry = identity.expiry
            upsertAccount(account)

            if let refreshedCerts = try? await LCSelfSignerPortalService.shared.fetchCertificates(
                team: team,
                session: session,
                accountID: account.id
            ) {
                certificates = refreshedCerts
            }

            persistSnapshot()
            lastNotice = outcome.message
            return outcome.message
        } catch {
            handleOperationError(error)
            throw error
        }
    }

    func revokeCertificate(serial: String) async throws {
        guard var account = activeAccount else {
            throw LCSelfSignerError.notSignedIn
        }
        let team = try Self.makePortalTeam(from: account)

        beginBusy("Revoking certificate…", progress: 0.30)
        lastError = nil
        defer { endBusy() }

        do {
            let session = try await LCSelfSignerAuthService.shared.loadValidSession(
                accountID: account.id,
                settings: settings,
                appleID: account.appleID
            )

            try await LCSelfSignerPortalService.shared.revokeCertificate(
                serial: serial,
                team: team,
                session: session,
                accountID: account.id
            )

            let targetNorm = Self.normalizedSerial(serial)
            certificates.removeAll { Self.normalizedSerial($0.serialNumber) == targetNorm }

            if let activeSerial = account.activeCertificateSerial,
               Self.normalizedSerial(activeSerial) == targetNorm {
                account.activeCertificateSerial = nil
                account.activeCertificateName = nil
                account.activeCertificateExpiry = nil
                upsertAccount(account)
            }

            persistSnapshot()
            lastNotice = "Revoked certificate \(serial)."
        } catch {
            handleOperationError(error)
            throw error
        }
    }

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
            lastNotice = message
            return message
        } catch {
            handleOperationError(error)
            throw error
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

    // MARK: - Two-Factor Continuation Helpers

    private func requestTwoFactorReply(for prompt: LCTwoFactorPromptKind) async -> LCTwoFactorUserReply {
        cancelPendingTwoFactorIfNeeded()
        pendingTwoFactorPrompt = prompt
        return await withCheckedContinuation { continuation in
            self.pendingTwoFactorContinuation = continuation
        }
    }

    private func cancelPendingTwoFactorIfNeeded() {
        pendingTwoFactorPrompt = nil
        if let continuation = pendingTwoFactorContinuation {
            pendingTwoFactorContinuation = nil
            continuation.resume(returning: .cancel)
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

    private func loadSnapshotFromDisk() {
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

    private func persistSnapshot() {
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

    private func reloadPairingStatusFromKeychain() {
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

    private func seedSelfLiveContainerRecordIfNeeded() {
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

    private func bindUnassignedSelfRecord(to account: LCSignerAccountRecord) {
        guard let idx = sideloadedApps.firstIndex(where: \.isSelfLiveContainer) else { return }
        if sideloadedApps[idx].accountID.isEmpty {
            sideloadedApps[idx].accountID = account.id
        }
        if sideloadedApps[idx].teamID.isEmpty {
            sideloadedApps[idx].teamID = account.selectedTeamID
        }
    }

    private func upsertAccount(_ account: LCSignerAccountRecord) {
        if let idx = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[idx] = account
        } else {
            accounts.append(account)
        }
    }

    private func upsertSideloadedApp(_ record: LCSideloadedAppRecord) {
        if let idx = sideloadedApps.firstIndex(where: {
            $0.signedBundleID.caseInsensitiveCompare(record.signedBundleID) == .orderedSame
                || (record.isSelfLiveContainer && $0.isSelfLiveContainer)
        }) {
            sideloadedApps[idx] = record
        } else {
            sideloadedApps.append(record)
        }
    }

    private func mergeUpdatedApps(_ updated: [LCSideloadedAppRecord]) {
        for app in updated {
            upsertSideloadedApp(app)
        }
    }

    private func requireRPPairingContext() async throws -> (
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

    private func handleOperationError(_ error: Error) {
        if error is CancellationError {
            return
        }
        let clean = LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
        lastError = clean
        if case LCSelfSignerError.sessionExpired(let appleID) = error {
            let trimmed = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
            prefilledSignInAppleID = trimmed.isEmpty ? activeAccount?.appleID : trimmed
            isSignInSheetPresented = true
        }
    }

    // MARK: - Busy State Helpers

    private func beginBusy(_ message: String, progress: Double?) {
        isBusy = true
        busyMessage = message
        busyProgress = progress.map { max(0, min(1, $0)) } ?? 0
    }

    private func updateBusy(_ message: String, progress: Double?) {
        busyMessage = message
        if let progress {
            busyProgress = max(0, min(1, progress))
        }
    }

    private func endBusy() {
        isBusy = false
        busyMessage = ""
        busyProgress = 0
    }

    // MARK: - Self-Reinstall Defaults Sanitization & Offline Host Cert Auto-Sync

    private func sanitizeLaunchDefaultsBeforeSelfReinstall() {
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

    private func autoSyncHostCertificateFromLocalKeychainIfNeeded() {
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

    private func requestNotificationPermissionBestEffort() async {
        let center = UNUserNotificationCenter.current()
        let current = await center.notificationSettings()
        if current.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    private static func formatPairingPIN(_ pin: String) -> String {
        let digits = pin.filter(\.isNumber)
        if digits.count == 6 {
            return "\(digits.prefix(3)) \(digits.suffix(3))"
        }
        return pin.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func postPairingPINNotification(pin: String) {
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
        UNUserNotificationCenter.current().add(request)
    }

    private func postPairingCompleteNotificationIfBackgrounded() {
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

    private func clearPairingPINNotifications() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.pairingPINNotificationID])
        center.removeDeliveredNotifications(withIdentifiers: [Self.pairingPINNotificationID])
    }

    private func scheduleExpiryReminders() {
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

    // MARK: - Static Parsing Helpers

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
