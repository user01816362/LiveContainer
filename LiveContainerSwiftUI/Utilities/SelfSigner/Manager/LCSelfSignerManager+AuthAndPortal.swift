//
//  LCSelfSignerManager+AuthAndPortal.swift
//  LiveContainerSwiftUI
//
//  Apple Account authentication, two-factor continuation handling,
//  team/account selection, and Apple Developer Portal metadata & certificates.
//

import Foundation
import SideSign

extension LCSelfSignerManager {

    // MARK: - Authentication & Accounts

    func signIn(appleID: String, password: String) async throws {
        guard !isBusy else {
            throw LCSelfSignerError.authenticationFailed("Another signing operation is in progress. Try again when it finishes.")
        }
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

            let key = LCSelfSignerKeychain.renewalKey(authResult.account.id)
            guard LCSelfSignerKeychain.saveString(password, forKey: key) else {
                // Do not leave a valid session with no renewal secret behind.
                LCSelfSignerKeychain.deleteSessionData(accountID: authResult.account.id)
                throw LCSelfSignerError.authenticationFailed("Keychain could not securely save the Developer Portal password, so automatic session renewal is unavailable. Check Keychain access and sign in again.")
            }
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
            let teamSummary = signedInAccount.selectedTeam.map { "\($0.name) (\($0.kind.displayName))" } ?? team.name
            lastNotice = "Signed in as \(signedInAccount.appleID).\(syncNote)"
            activeResultBanner = LCResultBannerPayload(
                style: .success,
                title: "Signed in as \(signedInAccount.appleID)",
                detail: syncNote.isEmpty ? teamSummary : "\(teamSummary) • Signing certificate synced",
                autoDismissAfter: .seconds(4)
            )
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
            handleOperationError(error) { [weak self] in
                _ = try? await self?.syncJITLessCertificateNow(forceRegenerate: false)
            }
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

    // MARK: - Two-Factor Continuation Helpers

    func answerTwoFactor(_ prompt: LCTwoFactorPromptKind) async -> LCTwoFactorUserReply {
        await requestTwoFactorReply(for: prompt)
    }

    private func requestTwoFactorReply(for prompt: LCTwoFactorPromptKind) async -> LCTwoFactorUserReply {
        cancelPendingTwoFactorIfNeeded()
        pendingTwoFactorPrompt = prompt
        return await withCheckedContinuation { continuation in
            self.pendingTwoFactorContinuation = continuation
        }
    }

    func cancelPendingTwoFactor() {
        cancelPendingTwoFactorIfNeeded()
    }

    private func cancelPendingTwoFactorIfNeeded() {
        pendingTwoFactorPrompt = nil
        if let continuation = pendingTwoFactorContinuation {
            pendingTwoFactorContinuation = nil
            continuation.resume(returning: .cancel)
        }
    }

    // MARK: - Portal Team Mapping

    static func makePortalTeam(from account: LCSignerAccountRecord) throws -> SideSign.Team {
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
}
