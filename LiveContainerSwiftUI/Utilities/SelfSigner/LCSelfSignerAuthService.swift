//
//  LCSelfSignerAuthService.swift
//  LiveContainerSwiftUI
//
//  Smart Hybrid Anisette provider and Apple Account SRP-6a authentication service.
//

import Foundation
import AnisetteKit
import SideSign

// Local names for the external signing library's types.
typealias LCAnisetteData = SideSign.AnisetteData
typealias LCAnisetteMode = SideSign.AnisetteMode
typealias LCAnisetteManager = SideSign.AnisetteDataManager
typealias LCAnisetteProviderError = SideSign.AnisetteError
typealias LCAnisetteKitError = AnisetteKit.AnisetteError
typealias LCPortal = SideSign.DeveloperPortal
typealias LCPortalAccount = SideSign.Account
typealias LCPortalAuthSession = SideSign.AuthSession
typealias LCPortalSession = SideSign.Session
typealias LCPortalTeam = SideSign.Team
typealias LCPortalError = SideSign.DeveloperPortalError
typealias LCPortalServerError = SideSign.ServerError
typealias LCTrustedPhoneNumber = SideSign.TrustedPhoneNumber
typealias LCTwoFactorRequest = SideSign.TwoFactorRequest
typealias LCTwoFactorResponse = SideSign.TwoFactorResponse

private final class LCAnisetteCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (String, String?) -> Void)?

    var value: (@Sendable (String, String?) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return handler
        }
        set {
            lock.lock()
            handler = newValue
            lock.unlock()
        }
    }
}

struct LCAnisetteAttempt: Sendable {
    let data: LCAnisetteData
    let sourceLabel: String
    let serverURL: URL?
    let library: LCAnisetteLibrary
}

actor LCSelfSignerAuthService {
    static let shared = LCSelfSignerAuthService()

    private static let defaultXcodeVersion = "26.0"

    private let anisetteManager: LCAnisetteManager
    private let anisetteCallbackBox = LCAnisetteCallbackBox()

    nonisolated var onAnisetteSuccess: (@Sendable (String, String?) -> Void)? {
        get { anisetteCallbackBox.value }
        set { anisetteCallbackBox.value = newValue }
    }

    private init() {
        let baseDir: URL
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            baseDir = appSupport
                .appendingPathComponent("SelfSigner", isDirectory: true)
                .appendingPathComponent("Anisette", isDirectory: true)
        } else {
            baseDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SelfSignerAnisette", isDirectory: true)
        }
        self.anisetteManager = LCAnisetteManager(mode: nil, baseDirectory: baseDir)
    }

    // MARK: - Smart Hybrid Anisette Provider

    func fetchAnisetteData(
        settings: LCSelfSignerSettings,
        forceFreshBlob: Bool = false,
        excludingHosts: Set<String> = []
    ) async throws -> LCAnisetteAttempt {
        let deviceUUID = LCSelfSignerKeychain.loadOrCreateAnisetteDeviceUUID()

        let result: LCAnisetteAttempt
        switch settings.anisetteStrategy {
        case .smartHybrid:
            do {
                result = try await fetchFromRemotePool(
                    settings: settings,
                    deviceUUID: deviceUUID,
                    forceFreshBlob: forceFreshBlob,
                    excludingHosts: excludingHosts
                )
            } catch let remoteError {
                do {
                    result = try await fetchFromODA(
                        deviceUUID: deviceUUID,
                        forceFreshBlob: forceFreshBlob
                    )
                } catch let odaError {
                    let remoteMsg = LCSelfSignerKeychain.scrubSensitiveTokens(remoteError.localizedDescription)
                    let odaMsg = LCSelfSignerKeychain.scrubSensitiveTokens(odaError.localizedDescription)
                    throw LCSelfSignerError.anisetteFailed(
                        "Remote Anisette servers and On-Device Anisette fallback both failed. Remote: \(remoteMsg). ODA: \(odaMsg)"
                    )
                }
            }

        case .remoteOnly:
            result = try await fetchFromRemotePool(
                settings: settings,
                deviceUUID: deviceUUID,
                forceFreshBlob: forceFreshBlob,
                excludingHosts: excludingHosts
            )

        case .odaFirst:
            do {
                result = try await fetchFromODA(
                    deviceUUID: deviceUUID,
                    forceFreshBlob: forceFreshBlob
                )
            } catch let odaError {
                do {
                    result = try await fetchFromRemotePool(
                        settings: settings,
                        deviceUUID: deviceUUID,
                        forceFreshBlob: forceFreshBlob,
                        excludingHosts: excludingHosts
                    )
                } catch let remoteError {
                    let odaMsg = LCSelfSignerKeychain.scrubSensitiveTokens(odaError.localizedDescription)
                    let remoteMsg = LCSelfSignerKeychain.scrubSensitiveTokens(remoteError.localizedDescription)
                    throw LCSelfSignerError.anisetteFailed(
                        "On-Device Anisette and remote fallback both failed. ODA: \(odaMsg). Remote: \(remoteMsg)"
                    )
                }
            }
        }

        onAnisetteSuccess?(result.sourceLabel, result.serverURL?.absoluteString)
        return result
    }

    // MARK: - Apple Account Sign-In

    private var needsInteractiveLogin = Set<String>()
    private var sessionChecks: [String: Task<LCPortalSession, Error>] = [:]

    // Actor isolation alone permits another login at every await. Keep one
    // owner through the complete portal exchange, including interactive 2FA.
    private var authenticating = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private func acquireAuthentication() async {
        if authenticating {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            authenticating = true
        }
    }

    private func releaseAuthentication() {
        if waiters.isEmpty {
            authenticating = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    func signIn(
        appleID: String,
        password: String,
        settings: LCSelfSignerSettings,
        twoFactorHandler: @escaping @Sendable (LCTwoFactorPromptKind) async -> LCTwoFactorUserReply
    ) async throws -> (account: LCSignerAccountRecord, session: LCPortalSession) {
        await acquireAuthentication()
        defer { releaseAuthentication() }
        try Task.checkCancellation()
        return try await authenticate(appleID: appleID, password: password, settings: settings,
                                      twoFactorHandler: twoFactorHandler)
    }

    private func authenticate(
        appleID: String,
        password: String,
        settings: LCSelfSignerSettings,
        renewing: (id: String, session: Data)? = nil,
        twoFactorHandler: @escaping @Sendable (LCTwoFactorPromptKind) async -> LCTwoFactorUserReply
    ) async throws -> (account: LCSignerAccountRecord, session: LCPortalSession) {
        let normalizedAppleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedAppleID.isEmpty, !password.isEmpty else {
            throw LCSelfSignerError.authenticationFailed("Apple Account email and password are required.")
        }

        let verificationHandler = Self.makeVerificationHandler(twoFactorHandler)
        var currentSettings = settings
        var excludedHosts = Set<String>()
        var forceFreshBlob = false
        var lastAnisette: LCAnisetteAttempt?

        // GsService2 answers -29004 / -80045 when the claimed client identity
        // doesn't match the ADI library that minted X-Apple-I-MD-M, and -80046
        // when that library is Android's. Drop the offending identity and retry
        // against another server/provider with fresh provisioning.
        var authSession: LCPortalAuthSession?
        for attempt in 0..<3 {
            let anisette = try await fetchAnisetteData(
                settings: currentSettings,
                forceFreshBlob: forceFreshBlob,
                excludingHosts: excludedHosts
            )
            lastAnisette = anisette
            do {
                authSession = try await LCPortal.shared.authenticate(
                    appleID: normalizedAppleID,
                    password: password,
                    anisetteData: anisette.data,
                    xcodeVersion: Self.defaultXcodeVersion,
                    verificationHandler: verificationHandler
                )
                break
            } catch let authError {
                if renewing != nil, authError is URLError { throw authError }
                guard Self.isAnisetteEnvironmentMismatch(authError) else {
                    throw Self.mapAuthError(authError)
                }
                Self.clearADIBlob(for: anisette)
                if renewing != nil || attempt == 2 {
                    let detail = LCSelfSignerKeychain.scrubSensitiveTokens(authError.localizedDescription)
                    throw LCSelfSignerError.authenticationFailed(
                        "\(detail) The stale Anisette identity was cleared; sign in again."
                    )
                }
                if let host = anisette.serverURL?.host?.lowercased() {
                    excludedHosts.insert(host)
                }
                forceFreshBlob = true
                currentSettings.anisetteStrategy = .remoteOnly
            }
        }
        guard let authSession else {
            let detail = lastAnisette?.sourceLabel ?? "Anisette"
            throw LCSelfSignerError.authenticationFailed("Could not obtain a valid Anisette environment (\(detail)). Sign in again.")
        }

        let portalTeams: [LCPortalTeam]
        do {
            portalTeams = try await LCPortal.shared.fetchTeams(
                for: authSession.account,
                session: authSession.session
            )
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        guard !portalTeams.isEmpty else {
            throw LCSelfSignerError.missingTeam
        }

        let accountID = Self.resolveAccountID(account: authSession.account, fallbackAppleID: normalizedAppleID, dsid: authSession.session.dsid)
        if let renewing {
            // A sign-out or interactive login may have happened while awaiting Apple.
            guard accountID == renewing.id,
                  LCSelfSignerKeychain.loadSessionData(accountID: accountID) == renewing.session,
                  let previous = try? JSONDecoder().decode(LCPortalSession.self, from: renewing.session),
                  previous.dsid == authSession.session.dsid else {
                throw LCSelfSignerError.sessionExpired(appleID: normalizedAppleID)
            }
        }
        let encodedSession = try JSONEncoder().encode(authSession.session)
        guard LCSelfSignerKeychain.saveSessionData(encodedSession, accountID: accountID) else {
            throw LCSelfSignerError.authenticationFailed("Could not persist Apple Account session in host Keychain.")
        }

        needsInteractiveLogin.remove(accountID)
        let teamRecords = portalTeams.map { Self.mapTeamRecord($0) }
        let preferredTeamID = teamRecords.first(where: { $0.kind.isPaid })?.teamID ?? teamRecords[0].teamID
        let rawDisplayName = authSession.account.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = rawDisplayName.isEmpty ? normalizedAppleID : rawDisplayName

        let accountRecord = LCSignerAccountRecord(
            id: accountID,
            appleID: normalizedAppleID,
            displayName: displayName,
            dsid: authSession.session.dsid,
            teams: teamRecords,
            selectedTeamID: preferredTeamID,
            activeCertificateSerial: nil,
            activeCertificateName: nil,
            activeCertificateExpiry: nil,
            lastSignedInAt: Date(),
            lastRefreshedAt: nil
        )

        return (accountRecord, authSession.session)
    }

    // MARK: - Session Loading & Header Refresh

    func loadValidSession(
        accountID: String,
        settings: LCSelfSignerSettings,
        appleID: String? = nil
    ) async throws -> LCPortalSession {
        try Task.checkCancellation()
        let check: Task<LCPortalSession, Error>
        if let pending = sessionChecks[accountID] {
            check = pending
        } else {
            check = Task {
                await self.acquireAuthentication()
                defer {
                    self.sessionChecks[accountID] = nil
                    self.releaseAuthentication()
                }
                return try await self.validateOrRenew(accountID: accountID, settings: settings, appleID: appleID)
            }
            sessionChecks[accountID] = check
        }
        // Cancelling one caller must not cancel another caller's shared login.
        let result = await check.result
        try Task.checkCancellation()
        return try result.get()
    }

    private func validateOrRenew(
        accountID: String,
        settings: LCSelfSignerSettings,
        appleID: String?
    ) async throws -> LCPortalSession {
        let trimmedAppleID = appleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedAppleID = trimmedAppleID.isEmpty ? accountID : trimmedAppleID

        guard let rawSessionData = LCSelfSignerKeychain.loadSessionData(accountID: accountID) else {
            throw LCSelfSignerError.sessionExpired(appleID: resolvedAppleID)
        }

        var storedSession: LCPortalSession
        do {
            storedSession = try JSONDecoder().decode(LCPortalSession.self, from: rawSessionData)
        } catch {
            throw LCSelfSignerError.sessionExpired(appleID: resolvedAppleID)
        }

        // Keep a usable token until expiry when automatic renewal is disabled.
        let expiresSoon = storedSession.expirationDate.map { $0.timeIntervalSinceNow <= 600 } ?? false
        let renewEarly = expiresSoon && !needsInteractiveLogin.contains(accountID)
            && LCSelfSignerKeychain.loadSessionData(accountID: accountID) == rawSessionData
            && LCSelfSignerKeychain.loadString(forKey: LCSelfSignerKeychain.renewalKey(accountID))?.isEmpty == false

        if storedSession.isValid && !renewEarly {
            storedSession.anisetteData = try await fetchAnisetteData(settings: settings).data
            // Check server validity before any signing operation can mutate the portal.
            let account = LCPortalAccount(appleID: resolvedAppleID, identifier: storedSession.dsid)
            do {
                _ = try await LCPortal.shared.fetchTeams(for: account, session: storedSession)
                return storedSession
            } catch {
                guard Self.isPortalExpiry(error) else { throw error }
            }
        }

        try Task.checkCancellation()
        guard !needsInteractiveLogin.contains(accountID),
              let password = LCSelfSignerKeychain.loadString(forKey: LCSelfSignerKeychain.renewalKey(accountID)),
              !password.isEmpty else {
            throw LCSelfSignerError.sessionExpired(appleID: resolvedAppleID)
        }
        if let newer = LCSelfSignerKeychain.loadSessionData(accountID: accountID), newer != rawSessionData,
           let refreshed = try? JSONDecoder().decode(LCPortalSession.self, from: newer),
           refreshed.dsid == storedSession.dsid, refreshed.isValid {
            return refreshed
        }
        if LCSelfSignerKeychain.loadSessionData(accountID: accountID) != rawSessionData {
            throw LCSelfSignerError.sessionExpired(appleID: resolvedAppleID)
        }
        do {
            let result = try await authenticate(
                appleID: resolvedAppleID, password: password, settings: settings,
                renewing: (accountID, rawSessionData),
                twoFactorHandler: { _ in .cancel }
            )
            return result.session
        } catch {
            try Task.checkCancellation()
            guard let failure = error as? LCSelfSignerError else { throw error }
            switch failure {
            case .authenticationCancelled, .authenticationFailed:
                if LCSelfSignerKeychain.loadSessionData(accountID: accountID) == rawSessionData {
                    self.needsInteractiveLogin.insert(accountID)
                }
            default:
                throw failure
            }
            throw LCSelfSignerError.sessionExpired(appleID: resolvedAppleID)
        }
    }

    nonisolated static func isPortalExpiry(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("session has expired") || message.contains("session expired")
    }

    // MARK: - Private Anisette Helpers

    private static func library(for serverURL: URL) -> LCAnisetteLibrary {
        guard let host = serverURL.host?.lowercased() else { return .mac }
        if LCAnisetteDefaults.poolHosts.contains(host) { return .pool }
        if LCAnisetteDefaults.macADIHosts.contains(host) { return .mac }
        if LCAnisetteDefaults.windowsADIHosts.contains(host) { return .windows }
        return .mac
    }

    private static func makeAnisetteOverrideHeaders(
        deviceUUID: UUID,
        library: LCAnisetteLibrary
    ) -> AnisetteRequestHeaders {
        var headers = AnisetteRequestHeaders()
        headers.clientInfo = library.clientInfo
        headers.userAgent = library.userAgent
        headers.deviceID = deviceUUID.uuidString.uppercased()
        return headers
    }

    private static func clearADIBlob(for attempt: LCAnisetteAttempt) {
        if let serverURL = attempt.serverURL {
            LCSelfSignerKeychain.clearADIBlob(serverURL: serverURL)
        } else if attempt.library == .android {
            LCSelfSignerKeychain.clearADIBlob(family: .oda)
        }
    }

    private func buildRemoteServerOrder(settings: LCSelfSignerSettings) -> [LCAnisetteServerConfig] {
        var candidates: [LCAnisetteServerConfig] = []
        var seenURLs = Set<String>()

        let customTrimmed = settings.customAnisetteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !customTrimmed.isEmpty, let customURL = Self.normalizedServerURL(from: customTrimmed) {
            let key = customURL.absoluteString.lowercased()
            if seenURLs.insert(key).inserted {
                let hostLabel = customURL.host(percentEncoded: false) ?? customURL.absoluteString
                candidates.append(
                    LCAnisetteServerConfig(
                        name: "Custom (\(hostLabel))",
                        url: customURL.absoluteString,
                        family: .custom,
                        isEnabled: true
                    )
                )
            }
        }

        let enabledDefaults = LCAnisetteDefaults.defaultServers.filter(\.isEnabled)
        if let lastWorking = settings.lastWorkingAnisetteURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !lastWorking.isEmpty,
           let preferred = enabledDefaults.first(where: { $0.url.caseInsensitiveCompare(lastWorking) == .orderedSame }) {
            let key = preferred.url.lowercased()
            if seenURLs.insert(key).inserted {
                candidates.append(preferred)
            }
        }

        for server in enabledDefaults {
            let key = server.url.lowercased()
            if seenURLs.insert(key).inserted {
                candidates.append(server)
            }
        }

        return candidates
    }

    private func fetchFromRemotePool(
        settings: LCSelfSignerSettings,
        deviceUUID: UUID,
        forceFreshBlob: Bool,
        excludingHosts: Set<String>
    ) async throws -> LCAnisetteAttempt {
        let servers = buildRemoteServerOrder(settings: settings)
        guard !servers.isEmpty else {
            throw LCSelfSignerError.anisetteFailed("No remote Anisette servers are configured.")
        }

        var lastError: Error?

        for server in servers {
            guard let serverURL = Self.normalizedServerURL(from: server.url) else {
                continue
            }
            if let host = serverURL.host?.lowercased(), excludingHosts.contains(host) {
                continue
            }
            let library = Self.library(for: serverURL)
            let overrideHeaders = Self.makeAnisetteOverrideHeaders(deviceUUID: deviceUUID, library: library)
            let existingBlob = forceFreshBlob ? nil : LCSelfSignerKeychain.loadADIBlob(serverURL: serverURL)
            do {
                let result = try await anisetteManager.fetchAnisetteData(
                    mode: .remote(server: serverURL),
                    identifier: deviceUUID,
                    existingAdiBlob: existingBlob,
                    headers: overrideHeaders
                )
                if let newBlob = result.newAdiBlob, !newBlob.isEmpty {
                    LCSelfSignerKeychain.saveADIBlob(newBlob, serverURL: serverURL)
                }
                let sanitized = Self.enforceRequiredClientHeaders(result.data, library: library)
                return LCAnisetteAttempt(
                    data: sanitized,
                    sourceLabel: server.name,
                    serverURL: serverURL,
                    library: library
                )
            } catch {
                // If an existing ADI blob failed on this server, discard it and provision once afresh.
                if existingBlob != nil {
                    LCSelfSignerKeychain.clearADIBlob(serverURL: serverURL)
                    anisetteManager.clearCache()
                    do {
                        let retryResult = try await anisetteManager.fetchAnisetteData(
                            mode: .remote(server: serverURL),
                            identifier: deviceUUID,
                            existingAdiBlob: nil,
                            headers: overrideHeaders
                        )
                        if let newBlob = retryResult.newAdiBlob, !newBlob.isEmpty {
                            LCSelfSignerKeychain.saveADIBlob(newBlob, serverURL: serverURL)
                        }
                        let sanitized = Self.enforceRequiredClientHeaders(retryResult.data, library: library)
                        return LCAnisetteAttempt(
                            data: sanitized,
                            sourceLabel: server.name,
                            serverURL: serverURL,
                            library: library
                        )
                    } catch let retryError {
                        LCSelfSignerKeychain.clearADIBlob(serverURL: serverURL)
                        lastError = retryError
                        continue
                    }
                }
                lastError = error
            }
        }

        let detail = lastError.map { LCSelfSignerKeychain.scrubSensitiveTokens($0.localizedDescription) }
            ?? "All configured remote Anisette servers failed to respond."
        throw LCSelfSignerError.anisetteFailed(detail)
    }

    private func fetchFromODA(
        deviceUUID: UUID,
        forceFreshBlob: Bool
    ) async throws -> LCAnisetteAttempt {
        let odaMode = LCAnisetteMode.remoteODA(
            sourceURL: LCAnisetteDefaults.defaultODASourceURL,
            fallbackURL: LCAnisetteDefaults.fallbackODASourceURL
        )
        let library: LCAnisetteLibrary = .android
        let overrideHeaders = Self.makeAnisetteOverrideHeaders(deviceUUID: deviceUUID, library: library)
        let existingBlob = forceFreshBlob ? nil : LCSelfSignerKeychain.loadADIBlob(family: .oda)

        do {
            let result = try await anisetteManager.fetchAnisetteData(
                mode: odaMode,
                identifier: deviceUUID,
                existingAdiBlob: existingBlob,
                headers: overrideHeaders
            )
            if let newBlob = result.newAdiBlob, !newBlob.isEmpty {
                LCSelfSignerKeychain.saveADIBlob(newBlob, family: .oda)
            }
            let sanitized = Self.enforceRequiredClientHeaders(result.data, library: library)
            return LCAnisetteAttempt(data: sanitized, sourceLabel: "On-Device Anisette (ODA)", serverURL: nil, library: library)
        } catch {
            if existingBlob != nil {
                LCSelfSignerKeychain.clearADIBlob(family: .oda)
                anisetteManager.clearCache()
                do {
                    let retryResult = try await anisetteManager.fetchAnisetteData(
                        mode: odaMode,
                        identifier: deviceUUID,
                        existingAdiBlob: nil,
                        headers: overrideHeaders
                    )
                    if let newBlob = retryResult.newAdiBlob, !newBlob.isEmpty {
                        LCSelfSignerKeychain.saveADIBlob(newBlob, family: .oda)
                    }
                    let sanitized = Self.enforceRequiredClientHeaders(retryResult.data, library: library)
                    return LCAnisetteAttempt(data: sanitized, sourceLabel: "On-Device Anisette (ODA)", serverURL: nil, library: library)
                } catch let retryError {
                    LCSelfSignerKeychain.clearADIBlob(family: .oda)
                    throw Self.mapAnisetteError(retryError)
                }
            }
            throw Self.mapAnisetteError(error)
        }
    }

    private static func enforceRequiredClientHeaders(
        _ data: LCAnisetteData,
        library: LCAnisetteLibrary
    ) -> LCAnisetteData {
        var copy = data
        copy.clientInfo = library.clientInfo
        copy.userAgent = library.userAgent
        return copy
    }

    private static func normalizedServerURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("://") {
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http",
                  url.host(percentEncoded: false) != nil else {
                return nil
            }
            return url
        }
        guard let url = URL(string: "https://\(trimmed)"), url.host(percentEncoded: false) != nil else {
            return nil
        }
        return url
    }

    // MARK: - Private Auth Mapping Helpers

    private static func makeVerificationHandler(
        _ twoFactorHandler: @escaping @Sendable (LCTwoFactorPromptKind) async -> LCTwoFactorUserReply
    ) -> LCPortal.VerificationHandler {
        { request in
            let promptKind: LCTwoFactorPromptKind
            switch request {
            case .selectDeliveryMethod(_, let phoneNumbers):
                promptKind = .chooseMethod(
                    phones: phoneNumbers.map { LCTwoFactorPhoneOption(id: $0.id, number: $0.number) }
                )
            case .trustedDevice(let error):
                promptKind = .trustedDeviceCode(errorMessage: error)
            case .sms(let phoneNumbers, let activeID, let error):
                promptKind = .smsCode(
                    phones: phoneNumbers.map { LCTwoFactorPhoneOption(id: $0.id, number: $0.number) },
                    activePhoneID: activeID,
                    errorMessage: error
                )
            case .voice(let phoneNumbers, let activeID, let error):
                promptKind = .voiceCode(
                    phones: phoneNumbers.map { LCTwoFactorPhoneOption(id: $0.id, number: $0.number) },
                    activePhoneID: activeID,
                    errorMessage: error
                )
            }

            let reply = await twoFactorHandler(promptKind)
            switch reply {
            case .code(let code):
                return .verificationCode(code.trimmingCharacters(in: .whitespacesAndNewlines))
            case .useTrustedDevice:
                return .requestTrustedDevice
            case .useSMS(let phoneID):
                return .requestSMS(phoneID: phoneID)
            case .useVoice(let phoneID):
                return .requestVoice(phoneID: phoneID)
            case .cancel:
                return .cancel
            }
        }
    }

    private static func mapTeamRecord(_ team: LCPortalTeam) -> LCSignerTeamRecord {
        let kind: LCTeamKind
        switch team.type {
        case .free: kind = .free
        case .individual: kind = .individual
        case .organization: kind = .organization
        case .unknown: kind = .unknown
        }
        return LCSignerTeamRecord(teamID: team.identifier, name: team.name, kind: kind)
    }

    private static func resolveAccountID(
        account: LCPortalAccount,
        fallbackAppleID: String,
        dsid: String
    ) -> String {
        let cleaned = account.appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !cleaned.isEmpty {
            return cleaned
        }
        if !fallbackAppleID.isEmpty {
            return fallbackAppleID
        }
        return dsid
    }

    /// Apple GSA codes meaning the Anisette device environment is invalid or
    /// inconsistent with the claimed client identity: -29004 environment mismatch,
    /// -80045 provenance mismatch, -80046 Android ADI rejection.
    private static func isAnisetteEnvironmentMismatch(_ error: Error) -> Bool {
        if case LCPortalServerError.underlyingError(let code, _) = error,
           [-29004, -80045, -80046].contains(code) {
            return true
        }
        let text = error.localizedDescription
        return text.contains("-29004") || text.contains("-80045") || text.contains("-80046")
    }

    private static func mapAnisetteError(_ error: Error) -> LCSelfSignerError {
        if let signerError = error as? LCSelfSignerError {
            return signerError
        }
        if let providerErr = error as? LCAnisetteProviderError {
            return .anisetteFailed(LCSelfSignerKeychain.scrubSensitiveTokens(providerErr.localizedDescription))
        }
        if let kitErr = error as? LCAnisetteKitError {
            return .anisetteFailed(LCSelfSignerKeychain.scrubSensitiveTokens(kitErr.localizedDescription))
        }
        return .anisetteFailed(LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription))
    }

    private static func mapAuthError(_ error: Error) -> LCSelfSignerError {
        if let signerError = error as? LCSelfSignerError {
            return signerError
        }
        if let portalError = error as? LCPortalError {
            switch portalError {
            case .userCancelled:
                return .authenticationCancelled
            default:
                return .authenticationFailed(LCSelfSignerKeychain.scrubSensitiveTokens(portalError.localizedDescription))
            }
        }
        return .authenticationFailed(LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription))
    }
}
