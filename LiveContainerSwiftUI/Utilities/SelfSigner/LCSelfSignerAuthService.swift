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

private final class LCPhoneCandidateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: [String] = []

    func record(_ phoneIDs: [String]) {
        lock.lock()
        defer { lock.unlock() }
        for id in phoneIDs where !ids.contains(id) { ids.append(id) }
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return ids
    }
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
        keepExistingIdentity: Bool = false
    ) async throws -> (data: LCAnisetteData, sourceLabel: String, serverURL: String?) {
        let deviceUUID = LCSelfSignerKeychain.loadOrCreateAnisetteDeviceUUID()

        let result: (data: LCAnisetteData, sourceLabel: String, serverURL: String?)
        switch settings.anisetteStrategy {
        case .smartHybrid:
            do {
                result = try await fetchFromRemotePool(
                    settings: settings,
                    deviceUUID: deviceUUID,
                    forceFreshBlob: forceFreshBlob,
                    keepExistingIdentity: keepExistingIdentity
                )
            } catch let remoteError {
                do {
                    result = try await fetchFromODA(deviceUUID: deviceUUID)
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
                keepExistingIdentity: keepExistingIdentity
            )

        case .odaFirst:
            do {
                result = try await fetchFromODA(deviceUUID: deviceUUID)
            } catch let odaError {
                do {
                    result = try await fetchFromRemotePool(
                        settings: settings,
                        deviceUUID: deviceUUID,
                        forceFreshBlob: forceFreshBlob,
                        keepExistingIdentity: keepExistingIdentity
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

        if !suppressAnisetteCallback {
            onAnisetteSuccess?(result.sourceLabel, result.serverURL)
        }
        return result
    }

    // MARK: - Apple Account Sign-In

    private var needsInteractiveLoginUntil: [String: Date] = [:]
    private var sessionChecks: [String: Task<LCPortalSession, Error>] = [:]

    private func requiresInteractiveLogin(_ accountID: String) -> Bool {
        guard let until = needsInteractiveLoginUntil[accountID] else { return false }
        if Date() < until { return true }
        needsInteractiveLoginUntil.removeValue(forKey: accountID)
        return false
    }

    private func requireInteractiveLogin(_ accountID: String) {
        needsInteractiveLoginUntil[accountID] = Date().addingTimeInterval(600)
    }

    private func clearInteractiveLogin(_ accountID: String) {
        needsInteractiveLoginUntil.removeValue(forKey: accountID)
    }

    // Actor isolation alone permits another login at every await. Keep one
    // owner through the complete portal exchange, including interactive 2FA.
    private var authenticating = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var suppressAnisetteCallback = false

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

    /// Signs someone else in for one install. The session stays in memory and
    /// nothing is written to the keychain, so their password and signing
    /// identity do not remain on this iPhone after the run.
    func signInGuest(
        appleID: String,
        password: String,
        settings: LCSelfSignerSettings,
        twoFactorHandler: @escaping @Sendable (LCTwoFactorPromptKind) async -> LCTwoFactorUserReply
    ) async throws -> (account: LCSignerAccountRecord, session: LCPortalSession) {
        await acquireAuthentication()
        defer { releaseAuthentication() }
        try Task.checkCancellation()
        suppressAnisetteCallback = true
        defer { suppressAnisetteCallback = false }
        return try await authenticate(
            appleID: appleID, password: password, settings: settings,
            persistSession: false, twoFactorHandler: twoFactorHandler
        )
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
        challengeOverride: (id: String, mode: String)? = nil,
        retryAttempt: Int = 0,
        freshIdentityAttempt: Int = 0,
        triedPhoneIDs: Set<String> = [],
        persistSession: Bool = true,
        twoFactorHandler: @escaping @Sendable (LCTwoFactorPromptKind) async -> LCTwoFactorUserReply
    ) async throws -> (account: LCSignerAccountRecord, session: LCPortalSession) {
        let normalizedAppleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedAppleID.isEmpty, !password.isEmpty else {
            throw LCSelfSignerError.authenticationFailed("Apple Account email and password are required.")
        }

        let asXcode = settings.presentAsXcodeIdentity
        LCPortal.shared.customHeaders.grandSlam.presentAsXcode = asXcode
        let anisette = try await fetchAnisetteData(
            settings: settings,
            forceFreshBlob: freshIdentityAttempt > 0 || (asXcode && renewing == nil),
            keepExistingIdentity: renewing != nil
        )
        let phoneCandidates = LCPhoneCandidateBox()
        let verificationHandler = Self.makeVerificationHandler(
            twoFactorHandler,
            challengeOverride: challengeOverride,
            phoneCandidates: phoneCandidates
        )

        let authSession: LCPortalAuthSession
        do {
            authSession = try await LCPortal.shared.authenticate(
                appleID: normalizedAppleID,
                password: password,
                anisetteData: anisette.data,
                xcodeVersion: Self.defaultXcodeVersion,
                verificationHandler: verificationHandler
            )
        } catch let authError {
            if renewing != nil, authError is URLError { throw authError }
            // HTTP 412 with a live challenge means Apple already sent a code to a
            // different trusted number. Ask once for Apple's own number so the
            // code already sent can be verified instead of ending sign-in.
            if renewing == nil, challengeOverride == nil, retryAttempt < 4,
               let override = Self.parseLiveChallenge(from: authError) {
                return try await authenticate(
                    appleID: appleID, password: password, settings: settings,
                    challengeOverride: override, retryAttempt: retryAttempt + 1,
                    freshIdentityAttempt: freshIdentityAttempt, triedPhoneIDs: triedPhoneIDs,
                    persistSession: persistSession,
                    twoFactorHandler: twoFactorHandler
                )
            }
            // Apple returns "Verification codes can't be sent to this phone
            // number at this time" when a code is requested for a stale phone
            // ID (e.g. "1" on an account whose trusted phone now has ID 2).
            // Carry Apple's actual ID from a 412 challenge when present, or try
            // the other trusted phone IDs Apple supplied during this sign-in,
            // instead of failing on a hardcoded first number.
            if renewing == nil, retryAttempt < 6, Self.isSMSDeliveryFailure(authError) {
                var nextTried = triedPhoneIDs
                if let current = challengeOverride?.id { nextTried.insert(current) }
                let liveID = Self.parseLiveChallenge(from: authError)?.id
                let nextID = liveID.map { !nextTried.contains($0) ? $0 : nil }
                    ?? phoneCandidates.snapshot().first { !nextTried.contains($0) }
                if let nextID {
                    return try await authenticate(
                        appleID: appleID, password: password, settings: settings,
                        challengeOverride: (id: nextID, mode: challengeOverride?.mode ?? "sms"),
                        retryAttempt: retryAttempt + 1,
                        freshIdentityAttempt: freshIdentityAttempt,
                        triedPhoneIDs: nextTried,
                        persistSession: persistSession,
                        twoFactorHandler: twoFactorHandler
                    )
                }
            }
            // Since 2026-12-20 Apple refuses roughly half of freshly provisioned
            // macOS-ADI identities at first sign-in with -29004 ("possible
            // environment mismatch"), while another identity from the same server
            // works. Discard the refused identity and provision up to four fresh
            // identities per server before falling back to another macOS-ADI
            // server before failing sign-in.
            // "Your session has expired" is not one of those codes. It means the
            // token was rejected, and the identity that minted it is still the
            // right one. Replacing it makes Apple check the password against an
            // unbound identity and answer -20970, so a renewal keeps its blob.
            if renewing == nil && retryAttempt < 12 &&
                Self.isAnisetteEnvironmentMismatch(authError) {
                // Refused identities on the same ADI library are removed so the
                // next attempt provisions a fresh one rather than repeating it.
                Self.clearSiblingADIBlobs(for: anisette.serverURL)
                anisetteManager.clearCache()
                if freshIdentityAttempt < 6,
                   anisette.serverURL != nil {
                    return try await authenticate(
                        appleID: appleID, password: password, settings: settings,
                        challengeOverride: challengeOverride, retryAttempt: retryAttempt + 1,
                        freshIdentityAttempt: freshIdentityAttempt + 1,
                        triedPhoneIDs: triedPhoneIDs,
                        persistSession: persistSession,
                        twoFactorHandler: twoFactorHandler
                    )
                }
                if let alternate = Self.alternateServerURL(to: anisette.serverURL) {
                    var retrySettings = settings
                    retrySettings.anisetteStrategy = .remoteOnly
                    retrySettings.preferredAnisetteServerURL = alternate.absoluteString
                    return try await authenticate(
                        appleID: appleID, password: password, settings: retrySettings,
                        challengeOverride: challengeOverride, retryAttempt: retryAttempt + 1,
                        freshIdentityAttempt: 0,
                        triedPhoneIDs: triedPhoneIDs,
                        persistSession: persistSession,
                        twoFactorHandler: twoFactorHandler
                    )
                }
            }
            throw Self.mapAuthError(authError)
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
            // A sign-out or a newer sign-in may have happened while this
            // renewal was waiting on Apple. That is not an expired session:
            // the account changed underneath us, so the result is discarded
            // and the caller keeps what is already saved.
            guard accountID == renewing.id,
                  LCSelfSignerKeychain.loadSessionData(accountID: accountID) == renewing.session,
                  let previous = try? JSONDecoder().decode(LCPortalSession.self, from: renewing.session),
                  previous.dsid == authSession.session.dsid else {
                throw LCSelfSignerError.authenticationCancelled
            }
        }
        if persistSession {
            let encodedSession = try JSONEncoder().encode(authSession.session)
            guard LCSelfSignerKeychain.saveSessionData(encodedSession, accountID: accountID) else {
                throw LCSelfSignerError.authenticationFailed("Could not persist Apple Account session in host Keychain.")
            }
            if let host = anisette.serverURL, !host.isEmpty {
                _ = LCSelfSignerKeychain.saveString(host, forKey: LCSelfSignerKeychain.anisetteHostKey(accountID))
            }
            clearInteractiveLogin(accountID)
        }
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
        appleID: String? = nil,
        forceRefresh: Bool = false
    ) async throws -> LCPortalSession {
        try Task.checkCancellation()
        let check: Task<LCPortalSession, Error>
        if let pending = sessionChecks[accountID], !forceRefresh {
            check = pending
        } else {
            check = Task {
                await self.acquireAuthentication()
                defer {
                    self.sessionChecks[accountID] = nil
                    self.releaseAuthentication()
                }
                return try await self.validateOrRenew(
                    accountID: accountID, settings: settings, appleID: appleID, forceRefresh: forceRefresh
                )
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
        appleID: String?,
        forceRefresh: Bool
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
        let renewEarly = expiresSoon && !requiresInteractiveLogin(accountID)
            && LCSelfSignerKeychain.loadSessionData(accountID: accountID) == rawSessionData
            && LCSelfSignerKeychain.loadString(forKey: LCSelfSignerKeychain.renewalKey(accountID))?.isEmpty == false

        // Apple binds X-Apple-GS-Token to the Anisette identity (device ID,
        // machine ID, client info) that minted it. Never swap anisette data on a
        // live token: that produces Apple's "Your session has expired. Please
        // log in. (-1)" moments after a successful sign-in. Re-authenticate
        // instead so the new token and anisette data are minted together.
        if storedSession.isValid && !renewEarly && !forceRefresh {
            let account = LCPortalAccount(appleID: resolvedAppleID, identifier: storedSession.dsid)
            do {
                _ = try await LCPortal.shared.fetchTeams(for: account, session: storedSession)
                return storedSession
            } catch {
                guard Self.isPortalExpiry(error) else { throw error }
            }
        }

        try Task.checkCancellation()
        guard !requiresInteractiveLogin(accountID),
              let password = LCSelfSignerKeychain.loadString(forKey: LCSelfSignerKeychain.renewalKey(accountID)),
              !password.isEmpty else {
            throw LCSelfSignerError.sessionExpired(appleID: resolvedAppleID)
        }
        // The token is bound to the identity that minted it. Pin renewal to the
        // server that holds that identity so the password is replayed with it,
        // not with a blob provisioned by whichever server answers first.
        var renewalSettings = settings
        if renewalSettings.preferredAnisetteServerURL?.isEmpty != false,
           let bound = LCSelfSignerKeychain.loadString(forKey: LCSelfSignerKeychain.anisetteHostKey(accountID))
               ?? settings.lastWorkingAnisetteURL, !bound.isEmpty {
            renewalSettings.preferredAnisetteServerURL = bound
        }
        // A renewal must not fall through to On-Device Anisette. That path
        // provisions a different identity, and the password would then be
        // checked against one Apple never bound to the account.
        if renewalSettings.anisetteStrategy != .remoteOnly {
            renewalSettings.anisetteStrategy = .remoteOnly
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
                appleID: resolvedAppleID, password: password, settings: renewalSettings,
                renewing: (accountID, rawSessionData),
                twoFactorHandler: { _ in .cancel }
            )
            return result.session
        } catch {
            try Task.checkCancellation()
            // A renewal is a password replay. It fails for reasons that have
            // nothing to do with the saved token: a cancelled prompt, a server
            // fault, a password Apple rejected. Only an explicit session
            // rejection means the token is dead. Everything else keeps the
            // saved session and surfaces the real error, instead of telling
            // the user their session expired.
            if Self.isTransientRenewalError(error) { throw error }
            let saved = LCSelfSignerKeychain.loadSessionData(accountID: accountID)
            if case LCSelfSignerError.authenticationCancelled = error, saved != rawSessionData {
                // The session changed while this renewal waited on Apple. A
                // newer one is already saved, so use it. A deleted one is the
                // only case that still needs a sign-in.
                if let saved,
                   let newer = try? JSONDecoder().decode(LCPortalSession.self, from: saved),
                   newer.dsid == storedSession.dsid, newer.isValid {
                    return newer
                }
                throw LCSelfSignerError.sessionExpired(appleID: resolvedAppleID)
            }
            // Apple rejecting the token is the only reason to stop retrying.
            // The rejection arrives as an authentication failure, not as
            // sessionExpired, so the latch has to key off the rejection text.
            let alreadyExpired = { if case LCSelfSignerError.sessionExpired = error { return true }; return false }()
            if saved == rawSessionData, (Self.isPortalExpiry(error) || alreadyExpired) {
                requireInteractiveLogin(accountID)
            }
            throw error
        }
    }

    nonisolated static func isTransientRenewalError(_ error: Error) -> Bool {
        if error is URLError { return true }
        let message = error.localizedDescription.lowercased()
        return message.contains("anisette") || message.contains("timed out")
            || message.contains("error sending request") || message.contains("(429 ")
            || message.contains("server error (5")
    }

    nonisolated static func isPortalExpiry(_ error: Error) -> Bool {
        let message = error.localizedDescription.lowercased()
        return message.contains("session has expired") || message.contains("session expired")
            || message.contains("developer error 1100") || message.contains("http 401")
    }

    // MARK: - Private Anisette Helpers

    /// Match the claimed client identity to the ADI library that will mint
    /// X-Apple-I-MD-M. All enabled servers run Apple's macOS ADI library and
    /// accept CURRENT_MAC_CLIENT_INFO (`Mac OS X;26.6`, never `macOS;` which
    /// Apple's GSA edge rejects with HTTP 503). Windows ADI uses the iTunes PC
    /// identity if the user explicitly selects that server.
    private static func makeAnisetteOverrideHeaders(
        deviceUUID: UUID,
        serverURL: URL? = nil,
        asXcode: Bool = false
    ) -> AnisetteRequestHeaders {
        var headers = AnisetteRequestHeaders()
        let isWindows = serverURL.map { url in
            LCAnisetteDefaults.defaultServers.contains {
                $0.family == .windows && $0.url.caseInsensitiveCompare(url.absoluteString) == .orderedSame
            }
        } ?? false
        if isWindows {
            headers.clientInfo = LCAnisetteDefaults.windowsClientInfo
            headers.userAgent = LCAnisetteDefaults.akdUserAgent
        } else if asXcode {
            headers.clientInfo = LCAnisetteDefaults.xcodeClientInfo
            headers.userAgent = LCAnisetteDefaults.xcodeUserAgent
        } else {
            headers.clientInfo = LCAnisetteDefaults.clientInfo
            headers.userAgent = LCAnisetteDefaults.userAgent
        }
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

    /// An explicit server selection from the Anisette Server menu pins that server.
    private func buildPinnedServerOrder(settings: LCSelfSignerSettings) -> [LCAnisetteServerConfig] {
        guard let raw = settings.preferredAnisetteServerURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = Self.normalizedServerURL(from: raw) else {
            return []
        }
        if let match = LCAnisetteDefaults.defaultServers.first(where: {
            $0.url.caseInsensitiveCompare(url.absoluteString) == .orderedSame
        }) {
            return [match]
        }
        if let customURL = Self.normalizedServerURL(from: settings.customAnisetteURL),
           customURL.absoluteString.caseInsensitiveCompare(url.absoluteString) == .orderedSame {
            let hostLabel = customURL.host(percentEncoded: false) ?? customURL.absoluteString
            return [LCAnisetteServerConfig(name: "Selected (\(hostLabel))", url: customURL.absoluteString, family: .custom, isEnabled: true)]
        }
        // A renewal pins the server that minted the session even when it is no
        // longer in the enabled list. Returning nothing here would make
        // fetchFromRemotePool walk every other server and provision a new
        // identity, so the bound server is used on its own instead.
        let hostLabel = url.host(percentEncoded: false) ?? url.absoluteString
        return [LCAnisetteServerConfig(name: "Bound (\(hostLabel))", url: url.absoluteString, family: .custom, isEnabled: true)]
    }

    /// Only servers on the same ADI library interchange identities. Clear a
    /// refused identity from its exact library siblings, never across libraries.
    private static func clearSiblingADIBlobs(for failedURL: String?) {
        guard let failedURL,
              let failedHost = normalizedServerURL(from: failedURL)?.host?.lowercased(),
              !failedHost.isEmpty else {
            // An ODA failure has no remote host; clear only the ODA identity.
            LCSelfSignerKeychain.clearADIBlob(family: .oda)
            return
        }
        guard let family = LCAnisetteDefaults.defaultServers.first(where: {
            normalizedServerURL(from: $0.url).flatMap({ $0.host })?.lowercased() == failedHost
        })?.family else {
            LCSelfSignerKeychain.clearADIBlob(host: failedHost)
            return
        }
        LCSelfSignerKeychain.clearADIBlob(host: failedHost)
        guard family == .mac || family == .newerMac else { return }
        for server in LCAnisetteDefaults.defaultServers where server.family == family {
            guard let host = normalizedServerURL(from: server.url).flatMap({ $0.host })?.lowercased(),
                  host != failedHost else { continue }
            LCSelfSignerKeychain.clearADIBlob(host: host)
        }
    }

    private static func alternateServerURL(to failedURL: String?) -> URL? {
        let failedHost = failedURL.flatMap { normalizedServerURL(from: $0) }?.host?.lowercased()
        for server in LCAnisetteDefaults.defaultServers.filter(\.isEnabled) {
            guard let url = normalizedServerURL(from: server.url),
                  url.host?.lowercased() != failedHost else { continue }
            return url
        }
        return nil
    }

    private func fetchFromRemotePool(
        settings: LCSelfSignerSettings,
        deviceUUID: UUID,
        forceFreshBlob: Bool,
        keepExistingIdentity: Bool = false
    ) async throws -> (data: LCAnisetteData, sourceLabel: String, serverURL: String?) {
        let pinned = buildPinnedServerOrder(settings: settings)
        let servers = pinned.isEmpty ? buildRemoteServerOrder(settings: settings) : pinned
        guard !servers.isEmpty else {
            throw LCSelfSignerError.anisetteFailed("No remote Anisette servers are configured.")
        }

        var lastError: Error?

        for server in servers {
            guard let serverURL = Self.normalizedServerURL(from: server.url),
                  let host = serverURL.host?.lowercased() else {
                continue
            }
            // AnisetteKit's AnisetteClient.runProvisioningFlow implements the v3
            // provisioning handshake (lookup -> SPIM -> WebSocket
            // /v3/provisioning_session -> CPIM -> PTM/TK -> adi.pb) with the full
            // GrandSlam header set and dynamic X-Apple-I-MD-RINFO. Custom direct
            // SPIM calls from iOS get HTTP 401 and leave -45063 pending ADI
            // sessions, so always let AnisetteKit/SideSign own provisioning.
            let overrideHeaders = Self.makeAnisetteOverrideHeaders(
                deviceUUID: deviceUUID, serverURL: serverURL,
                asXcode: settings.presentAsXcodeIdentity
            )
            // Apple binds an identity to the serial it was provisioned with.
            // A full sign-in must not reuse a blob made with a retired serial
            // (or one cached before we started recording it), or Apple refuses
            // it intermittently with -20970 / -22410. A token renewal keeps
            // its original identity even if its serial is old.
            let cachedSerial = LCSelfSignerKeychain.loadADIBlobSerial(host: host)
            // Every blob we write records its serial. A missing one is a legacy
            // blob from before serial recording, so a full sign-in replaces it.
            let serialRetired = !keepExistingIdentity &&
                cachedSerial != AnisetteConstants.defaultSerialNumber
            if serialRetired {
                LCSelfSignerKeychain.clearADIBlob(host: host)
                LCSelfSignerKeychain.clearADIBlob(family: server.family)
                anisetteManager.clearCache()
            }
            let existingBlob = (forceFreshBlob || serialRetired) ? nil :
                (LCSelfSignerKeychain.loadADIBlob(host: host)
                    ?? LCSelfSignerKeychain.loadLegacyADIBlob(family: server.family))

            do {
                let result = try await anisetteManager.fetchAnisetteData(
                    mode: .remote(server: serverURL),
                    identifier: deviceUUID,
                    existingAdiBlob: existingBlob,
                    headers: overrideHeaders
                )
                if let newBlob = result.newAdiBlob, !newBlob.isEmpty {
                    LCSelfSignerKeychain.saveADIBlob(
                        newBlob, host: host,
                        serialNumber: overrideHeaders.serialNumber ?? AnisetteConstants.defaultSerialNumber
                    )
                } else if existingBlob != nil, cachedSerial == nil {
                    // A blob from before serials were recorded was just accepted
                    // with the current serial, so record that serial now.
                    LCSelfSignerKeychain.saveADIBlob(
                        existingBlob!, host: host,
                        serialNumber: overrideHeaders.serialNumber ?? AnisetteConstants.defaultSerialNumber
                    )
                }
                return (result.data, server.name, serverURL.absoluteString)
            } catch {
                // A session-expiry answer means Apple rejected the token, not the
                // identity. The saved blob is still the one that minted it, so
                // keep it: provisioning a new one here makes the next sign-in
                // present a correct password under an identity Apple never bound
                // to the account, which it refuses as -20970.
                if Self.isPortalExpiry(error) {
                    lastError = error
                    continue
                }
                // Stale or cross-library blob: drop this host's identity and
                // provision one fresh identity through the server's WebSocket.
                // A renewal never does this. Its blob is the one the session was
                // minted with, and replacing it is what makes Apple reject the
                // correct password as -20970.
                if existingBlob != nil && !keepExistingIdentity {
                    LCSelfSignerKeychain.clearADIBlob(host: host)
                    LCSelfSignerKeychain.clearADIBlob(family: server.family)
                    anisetteManager.clearCache()
                    do {
                        let retryResult = try await anisetteManager.fetchAnisetteData(
                            mode: .remote(server: serverURL),
                            identifier: deviceUUID,
                            existingAdiBlob: nil,
                            headers: overrideHeaders
                        )
                        if let newBlob = retryResult.newAdiBlob, !newBlob.isEmpty {
                            LCSelfSignerKeychain.saveADIBlob(
                                newBlob, host: host,
                                serialNumber: overrideHeaders.serialNumber ?? AnisetteConstants.defaultSerialNumber
                            )
                        }
                        return (retryResult.data, server.name, serverURL.absoluteString)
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
        deviceUUID: UUID
    ) async throws -> (data: LCAnisetteData, sourceLabel: String, serverURL: String?) {
        let odaMode = LCAnisetteMode.remoteODA(
            sourceURL: LCAnisetteDefaults.defaultODASourceURL,
            fallbackURL: LCAnisetteDefaults.fallbackODASourceURL
        )
        let overrideHeaders = Self.makeAnisetteOverrideHeaders(deviceUUID: deviceUUID)
        let existingBlob = LCSelfSignerKeychain.loadLegacyADIBlob(family: .oda)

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
            return (result.data, "On-Device Anisette (ODA)", nil)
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
                    return (retryResult.data, "On-Device Anisette (ODA)", nil)
                } catch let retryError {
                    throw Self.mapAnisetteError(retryError)
                }
            }
            throw Self.mapAnisetteError(error)
        }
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

    private static func isSMSDeliveryFailure(_ error: Error) -> Bool {
        if case LCPortalError.tooManyAttempts = error { return true }
        let text = error.localizedDescription.lowercased()
        return text.contains("verification codes can") && text.contains("sent to this phone number")
    }

    /// An HTTP 412 body carrying a live phone challenge names the number Apple
    /// already sent a code to (e.g. ID 2 for an account whose phone changed).
    /// Accept the singular `trustedPhoneNumber` or the `trustedPhoneNumbers`
    /// array without requiring optional challenge fields.
    private static func parseLiveChallenge(from error: Error) -> (id: String, mode: String)? {
        var payload: String?
        if case LCPortalServerError.badServerResponse(_, let body) = error {
            payload = body
        } else if case LCPortalError.tooManyAttempts(let cause) = error {
            payload = cause
        }
        guard let text = payload ?? (error.localizedDescription.contains("{") ? error.localizedDescription : nil),
              let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var id: String?
        if let phone = json["trustedPhoneNumber"] as? [String: Any] {
            id = (phone["id"] as? NSNumber)?.stringValue ?? (phone["id"] as? String)
        }
        if (id ?? "").isEmpty,
           let phones = json["trustedPhoneNumbers"] as? [[String: Any]],
           let first = phones.first {
            id = (first["id"] as? NSNumber)?.stringValue ?? (first["id"] as? String)
        }
        guard let id, !id.isEmpty else { return nil }
        let mode = (json["mode"] as? String) ?? "sms"
        return (id, mode)
    }

    private static func makeVerificationHandler(
        _ twoFactorHandler: @escaping @Sendable (LCTwoFactorPromptKind) async -> LCTwoFactorUserReply,
        challengeOverride: (id: String, mode: String)? = nil,
        phoneCandidates: LCPhoneCandidateBox? = nil
    ) -> LCPortal.VerificationHandler {
        let base: LCPortal.VerificationHandler = { request in
            let promptKind: LCTwoFactorPromptKind
            switch request {
            case .selectDeliveryMethod(_, let phoneNumbers):
                phoneCandidates?.record(phoneNumbers.map(\.id))
                promptKind = .chooseMethod(
                    phones: phoneNumbers.map { LCTwoFactorPhoneOption(id: $0.id, number: $0.number) }
                )
            case .trustedDevice(let error, let phoneNumbers):
                phoneCandidates?.record(phoneNumbers.map(\.id))
                promptKind = .trustedDeviceCode(
                    errorMessage: error,
                    phones: phoneNumbers.map { LCTwoFactorPhoneOption(id: $0.id, number: $0.number) }
                )
            case .sms(let phoneNumbers, let activeID, let error):
                phoneCandidates?.record(phoneNumbers.map(\.id) + [activeID])
                promptKind = .smsCode(
                    phones: phoneNumbers.map { LCTwoFactorPhoneOption(id: $0.id, number: $0.number) },
                    activePhoneID: activeID,
                    errorMessage: error
                )
            case .voice(let phoneNumbers, let activeID, let error):
                phoneCandidates?.record(phoneNumbers.map(\.id) + [activeID])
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
        guard let override = challengeOverride else { return base }
        return { request in
            if case .selectDeliveryMethod = request {
                return override.mode.lowercased() == "voice"
                    ? .requestVoice(phoneID: override.id)
                    : .requestSMS(phoneID: override.id)
            }
            return try await base(request)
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

    /// Apple GSA / ADI codes meaning this Anisette identity or its claimed
    /// client environment was refused because the anisette identity does not
    /// match the device it was provisioned as (-22410), or before the Apple
    /// Account password was checked (-29004 environment mismatch, -80045
    /// provenance mismatch, -80046 Android ADI, -45061 not provisioned).
    private static func isAnisetteEnvironmentMismatch(_ error: Error) -> Bool {
        let codes = [-22410, -29004, -80045, -80046, -45061]
        if case LCPortalServerError.underlyingError(let code, _) = error,
           codes.contains(code) {
            return true
        }
        let text = error.localizedDescription
        return codes.contains { text.contains("\($0)") }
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
        let detail = LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
        // Since 2026-12-25 Apple answers the first sign-in request with -20970
        // before it checks the password, so the words it sends are wrong.
        // Repeating them makes people change a correct password and can lock
        // the account.
        if detail.contains("-20970") {
            return .authenticationFailed(
                "Apple turned the sign-in down before checking your password (-20970). Check the email address for a typo. If it is right, another password or another attempt will not help and can lock the account."
            )
        }
        if isAnisetteEnvironmentMismatch(error) {
            let hint = detail.contains("-22410")
                ? " The Anisette identity was made for different device details than this sign-in; a fresh identity was requested."
                : " Apple did not accept the device details from this Anisette server before checking your password."
            return .authenticationFailed("\(detail)\(hint) Pick another server in the Anisette Server menu or try again later.")
        }
        return .authenticationFailed(detail)
    }
}
