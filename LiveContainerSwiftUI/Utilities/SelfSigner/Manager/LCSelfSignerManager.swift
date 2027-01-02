//
//  LCSelfSignerManager.swift
//  LiveContainerSwiftUI
//
//  Central @MainActor @Observable coordinator for LiveContainer SelfSigner:
//  observable state, lifecycle hooks, deep-link dispatch, diagnostics,
//  and busy/error guard helpers.
//

import Foundation
import Observation
import SideSign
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
    var activeResultBanner: LCResultBannerPayload? = nil
    var lastAnisetteSource: String?

    var pendingTwoFactorPrompt: LCTwoFactorPromptKind?
    var isPairingInProgress: Bool = false
    var livePairingPIN: String?
    var pairingStageMessage: String?
    var pairingNotificationHint: String?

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

    internal var isSecondaryLiveContainer: Bool {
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
            return "UDP port 51820 is already in use by another app. Close other sideloading apps and retry."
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

    // MARK: - Non-Observed State

    @ObservationIgnored private var isInitialized = false
    @ObservationIgnored internal var pendingTwoFactorContinuation: CheckedContinuation<LCTwoFactorUserReply, Never>?
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []
    @ObservationIgnored internal var activeOperationTask: Task<Void, Never>?
    @ObservationIgnored internal var activeOperationID: UUID?

    internal static let expiryNotificationPrefix = "lc.selfsigner.expiry."
    internal static let pairingPINNotificationID = "lc.selfsigner.pairing.pin"

    // MARK: - Initialization & Lifecycle

    private init() {
        guard !isSecondaryLiveContainer else { return }
        bootstrapStateIfNeeded()
        autoSyncHostCertificateFromLocalKeychainIfNeeded()
        registerLifecycleObservers()
        configureAnisetteCallback()
    }

    internal func startWireGuardIfNeeded() {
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

    internal func bootstrapStateIfNeeded() {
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

    static let refreshOnLaunchKey = "lc.selfsigner.refreshSigningSessionOnLaunch"
    @ObservationIgnored private var checkedLaunchSession = false

    func checkSigningSessionOnLaunch() async {
        guard !isSecondaryLiveContainer, !checkedLaunchSession else { return }
        checkedLaunchSession = true
        let refreshOnLaunch = (UserDefaults.standard.object(forKey: Self.refreshOnLaunchKey) as? Bool) ?? true
        guard refreshOnLaunch,
              let account = activeAccount, !isSignInSheetPresented, !isBusy else { return }
        beginBusy("Checking Apple Account session…", progress: nil)
        defer { endBusy() }
        do {
            _ = try await LCSelfSignerAuthService.shared.loadValidSession(
                accountID: account.id, settings: settings, appleID: account.appleID
            )
        } catch {
            guard !Task.isCancelled, activeAccount?.id == account.id,
                  !isSignInSheetPresented else { return }
            handleOperationError(error)
        }
    }

    func handleAppDidBecomeActive() async {
        guard !isSecondaryLiveContainer else { return }
        bootstrapStateIfNeeded()
        autoSyncHostCertificateFromLocalKeychainIfNeeded()
        reloadPairingStatusFromKeychain()
        clearPairingPINNotifications()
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
        if isPairingInProgress, let pin = livePairingPIN {
            postPairingPINNotification(pin: pin)
        }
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

        let probe = await LCSelfSignerWireGuardServer.probeLoopbackAsync(timeout: 1.5)

        var updated = pairingStatus
        updated.loopbackActive = probe.active
        updated.loopbackBackend = probe.backend
        updated.wireGuardPortOccupiedByOtherApp = LCSelfSignerWireGuardServer.shared.isPortOccupiedByOtherApp
        updated.isOnWiFi = probe.isOnWiFi
        updated.isCellularOnly = probe.isCellularOnly
        updated.developerModeEnabled = probe.developerModeEnabled
        pairingStatus = updated
    }

    // MARK: - Busy State & Guard Helpers

    struct LCCertificateConflict: Identifiable {
        let id = UUID()
        let message: String
        let retry: @MainActor () async -> Void
    }

    var certificateConflict: LCCertificateConflict?

    internal func handleOperationError(
        _ error: Error,
        retry: (@MainActor () async -> Void)? = nil
    ) {
        // A superseded or cancelled sign-in is not a failure to report.
        if error is CancellationError {
            return
        }
        if case LCSelfSignerError.authenticationCancelled = error {
            return
        }
        let clean = LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
        lastError = clean
        if LCSelfSignerPortalService.isMaximumCertificatesError(error) {
            // Like a conflict popup: offer to revoke a certificate and resume,
            // never silently revoke one and never strand the user on an error.
            certificateConflict = LCCertificateConflict(
                message: clean,
                retry: retry ?? { [weak self] in _ = try? await self?.refreshSelf() }
            )
            activeHubSection = .certificates
            isHubPresented = true
        } else if case LCSelfSignerError.sessionExpired(let appleID) = error {
            let trimmed = appleID.trimmingCharacters(in: .whitespacesAndNewlines)
            prefilledSignInAppleID = trimmed.isEmpty ? activeAccount?.appleID : trimmed
            isSignInSheetPresented = true
        } else if LCSelfSignerAuthService.isPortalExpiry(error), !isSignInSheetPresented {
            // A token can expire between validation and a later portal mutation.
            prefilledSignInAppleID = activeAccount?.appleID
            isSignInSheetPresented = true
        }
    }

    internal func beginBusy(_ message: String, progress: Double?) {
        isBusy = true
        busyMessage = message
        busyProgress = progress.map { max(0, min(1, $0)) } ?? 0
    }

    internal func updateBusy(_ message: String, progress: Double?) {
        busyMessage = message
        if let progress {
            busyProgress = max(0, min(1, progress))
        }
    }

    internal func endBusy() {
        isBusy = false
        busyMessage = ""
        busyProgress = 0
    }

    internal static func normalizedSerial(_ raw: String) -> String {
        let stripped = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
            .drop { $0 == "0" }
        return stripped.isEmpty ? "0" : String(stripped)
    }
}
