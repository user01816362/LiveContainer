//
//  LCSelfSignerAuthService.swift
//  LiveContainerSwiftUI
//
//  Smart Hybrid Anisette provider and Apple Account SRP-6a authentication service.
//

import Foundation
import AnisetteKit
import SideSign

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

actor LCSelfSignerAuthService {
    static let shared = LCSelfSignerAuthService()

    private static let defaultXcodeVersion = "26.0"

    private let anisetteManager: SideSign.AnisetteDataManager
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
        self.anisetteManager = SideSign.AnisetteDataManager(mode: nil, baseDirectory: baseDir)
    }

    // MARK: - Smart Hybrid Anisette Provider

    func fetchAnisetteData(
        settings: LCSelfSignerSettings
    ) async throws -> (data: SideSign.AnisetteData, sourceLabel: String, serverURL: String?) {
        let deviceUUID = LCSelfSignerKeychain.loadOrCreateAnisetteDeviceUUID()
        let overrideHeaders = Self.makeAnisetteOverrideHeaders(deviceUUID: deviceUUID)

        let result: (data: SideSign.AnisetteData, sourceLabel: String, serverURL: String?)
        switch settings.anisetteStrategy {
        case .smartHybrid:
            do {
                result = try await fetchFromRemotePool(
                    settings: settings,
                    deviceUUID: deviceUUID,
                    overrideHeaders: overrideHeaders
                )
            } catch let remoteError {
                do {
                    result = try await fetchFromODA(
                        deviceUUID: deviceUUID,
                        overrideHeaders: overrideHeaders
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
                overrideHeaders: overrideHeaders
            )

        case .odaFirst:
            do {
                result = try await fetchFromODA(
                    deviceUUID: deviceUUID,
                    overrideHeaders: overrideHeaders
                )
            } catch let odaError {
                do {
                    result = try await fetchFromRemotePool(
                        settings: settings,
                        deviceUUID: deviceUUID,
                        overrideHeaders: overrideHeaders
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

        onAnisetteSuccess?(result.sourceLabel, result.serverURL)
        return result
    }

    // MARK: - Apple Account Sign-In

    private var needsInteractiveLogin = Set<String>()
    private var sessionChecks: [String: Task<SideSign.Session, Error>] = [:]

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
    ) async throws -> (account: LCSignerAccountRecord, session: SideSign.Session) {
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
    ) async throws -> (account: LCSignerAccountRecord, session: SideSign.Session) {
        let normalizedAppleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedAppleID.isEmpty, !password.isEmpty else {
            throw LCSelfSignerError.authenticationFailed("Apple Account email and password are required.")
        }

        let anisette = try await fetchAnisetteData(settings: settings)
        let verificationHandler = Self.makeVerificationHandler(twoFactorHandler)

        let authSession: SideSign.AuthSession
        do {
            authSession = try await SideSign.DeveloperPortal.shared.authenticate(
                appleID: normalizedAppleID,
                password: password,
                anisetteData: anisette.data,
                xcodeVersion: Self.defaultXcodeVersion,
                verificationHandler: verificationHandler
            )
        } catch let authError {
            if renewing != nil, authError is URLError { throw authError }
            // If ODA was used first and Apple rejected the Android ADI token (-80046),
            // transparently retry once against the Mac/Windows remote pool.
            if settings.anisetteStrategy == .odaFirst && Self.isAndroidADIRejection(authError) {
                var remoteSettings = settings
                remoteSettings.anisetteStrategy = .remoteOnly
                let remoteAnisette = try await fetchAnisetteData(settings: remoteSettings)
                do {
                    authSession = try await SideSign.DeveloperPortal.shared.authenticate(
                        appleID: normalizedAppleID,
                        password: password,
                        anisetteData: remoteAnisette.data,
                        xcodeVersion: Self.defaultXcodeVersion,
                        verificationHandler: verificationHandler
                    )
                } catch {
                    if renewing != nil, error is URLError { throw error }
                    throw Self.mapAuthError(error)
                }
            } else {
                throw Self.mapAuthError(authError)
            }
        }

        let portalTeams: [SideSign.Team]
        do {
            portalTeams = try await SideSign.DeveloperPortal.shared.fetchTeams(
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
                  let previous = try? JSONDecoder().decode(SideSign.Session.self, from: renewing.session),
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
    ) async throws -> SideSign.Session {
        try Task.checkCancellation()
        let check: Task<SideSign.Session, Error>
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
    ) async throws -> SideSign.Session {
        let trimmedAppleID = appleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedAppleID = trimmedAppleID.isEmpty ? accountID : trimmedAppleID

        guard let rawSessionData = LCSelfSignerKeychain.loadSessionData(accountID: accountID) else {
            throw LCSelfSignerError.sessionExpired(appleID: resolvedAppleID)
        }

        var storedSession: SideSign.Session
        do {
            storedSession = try JSONDecoder().decode(SideSign.Session.self, from: rawSessionData)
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
            let account = SideSign.Account(appleID: resolvedAppleID, identifier: storedSession.dsid)
            do {
                _ = try await SideSign.DeveloperPortal.shared.fetchTeams(for: account, session: storedSession)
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
           let refreshed = try? JSONDecoder().decode(SideSign.Session.self, from: newer),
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

    private static func makeAnisetteOverrideHeaders(deviceUUID: UUID) -> AnisetteRequestHeaders {
        var headers = AnisetteRequestHeaders()
        headers.clientInfo = LCAnisetteDefaults.clientInfo
        headers.userAgent = LCAnisetteDefaults.userAgent
        headers.deviceID = deviceUUID.uuidString.uppercased()
        return headers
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
        overrideHeaders: AnisetteRequestHeaders
    ) async throws -> (data: SideSign.AnisetteData, sourceLabel: String, serverURL: String?) {
        let servers = buildRemoteServerOrder(settings: settings)
        guard !servers.isEmpty else {
            throw LCSelfSignerError.anisetteFailed("No remote Anisette servers are configured.")
        }

        var lastError: Error?

        for server in servers {
            guard let serverURL = Self.normalizedServerURL(from: server.url) else {
                continue
            }

            let existingBlob = LCSelfSignerKeychain.loadADIBlob(family: server.family)
            do {
                let result = try await anisetteManager.fetchAnisetteData(
                    mode: .remote(server: serverURL),
                    identifier: deviceUUID,
                    existingAdiBlob: existingBlob,
                    headers: overrideHeaders
                )
                if let newBlob = result.newAdiBlob, !newBlob.isEmpty {
                    LCSelfSignerKeychain.saveADIBlob(newBlob, family: server.family)
                }
                let sanitized = Self.enforceRequiredClientHeaders(result.data)
                return (sanitized, server.name, serverURL.absoluteString)
            } catch {
                // If an existing ADI blob failed on this family, retry once with a fresh provisioning blob.
                if existingBlob != nil {
                    anisetteManager.clearCache()
                    do {
                        let retryResult = try await anisetteManager.fetchAnisetteData(
                            mode: .remote(server: serverURL),
                            identifier: deviceUUID,
                            existingAdiBlob: nil,
                            headers: overrideHeaders
                        )
                        if let newBlob = retryResult.newAdiBlob, !newBlob.isEmpty {
                            LCSelfSignerKeychain.saveADIBlob(newBlob, family: server.family)
                        }
                        let sanitized = Self.enforceRequiredClientHeaders(retryResult.data)
                        return (sanitized, server.name, serverURL.absoluteString)
                    } catch let retryError {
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
        overrideHeaders: AnisetteRequestHeaders
    ) async throws -> (data: SideSign.AnisetteData, sourceLabel: String, serverURL: String?) {
        let odaMode = SideSign.AnisetteMode.remoteODA(
            sourceURL: LCAnisetteDefaults.defaultODASourceURL,
            fallbackURL: LCAnisetteDefaults.fallbackODASourceURL
        )
        let existingBlob = LCSelfSignerKeychain.loadADIBlob(family: .oda)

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
            let sanitized = Self.enforceRequiredClientHeaders(result.data)
            return (sanitized, "On-Device Anisette (ODA)", nil)
        } catch {
            if existingBlob != nil {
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
                    let sanitized = Self.enforceRequiredClientHeaders(retryResult.data)
                    return (sanitized, "On-Device Anisette (ODA)", nil)
                } catch let retryError {
                    throw Self.mapAnisetteError(retryError)
                }
            }
            throw Self.mapAnisetteError(error)
        }
    }

    private static func enforceRequiredClientHeaders(_ data: SideSign.AnisetteData) -> SideSign.AnisetteData {
        var copy = data
        copy.clientInfo = LCAnisetteDefaults.clientInfo
        copy.userAgent = LCAnisetteDefaults.userAgent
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
    ) -> SideSign.DeveloperPortal.VerificationHandler {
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

    private static func mapTeamRecord(_ team: SideSign.Team) -> LCSignerTeamRecord {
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
        account: SideSign.Account,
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

    private static func isAndroidADIRejection(_ error: Error) -> Bool {
        if case SideSign.ServerError.underlyingError(let code, _) = error, code == -80046 {
            return true
        }
        let text = error.localizedDescription
        return text.contains("-80046")
    }

    private static func mapAnisetteError(_ error: Error) -> LCSelfSignerError {
        if let signerError = error as? LCSelfSignerError {
            return signerError
        }
        if let sideSignErr = error as? SideSign.AnisetteError {
            return .anisetteFailed(LCSelfSignerKeychain.scrubSensitiveTokens(sideSignErr.localizedDescription))
        }
        if let kitErr = error as? AnisetteKit.AnisetteError {
            return .anisetteFailed(LCSelfSignerKeychain.scrubSensitiveTokens(kitErr.localizedDescription))
        }
        return .anisetteFailed(LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription))
    }

    private static func mapAuthError(_ error: Error) -> LCSelfSignerError {
        if let signerError = error as? LCSelfSignerError {
            return signerError
        }
        if let portalError = error as? SideSign.DeveloperPortalError {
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
