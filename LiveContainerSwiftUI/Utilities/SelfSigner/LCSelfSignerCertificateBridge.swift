//
//  LCSelfSignerCertificateBridge.swift
//  LiveContainerSwiftUI
//
//  Sole 1-way bridge from the isolated SelfSigner module into LiveContainer's
//  existing host Keychain signing storage (JIT-less guest signing, Modules, Studio Builder).
//

import Foundation
import Security
import SideSign

enum LCSelfSignerCertificateBridge {
    struct SyncOutcome: Sendable {
        let synced: Bool
        let teamID: String?
        let expiresAt: Date?
        let fingerprint: String?
        let replacedPrevious: Bool
        let message: String
    }

    /// Validates a PKCS#12 payload via LiveContainer's native `PKCS12Parser` and `LCUtils`
    /// and writes it into LiveContainer's host signing Keychain (`LCSharedUtils.saveCertificateData`).
    /// Refuses cross-team overwrites (Apple ties keychain access and App ID prefix to the
    /// team; TN2319 / QA1726) and reports when the active cert fingerprint changed so the
    /// caller can warn that guest apps will be re-signed on next launch.
    @MainActor
    @discardableResult
    static func syncToLiveContainerHostKeychain(
        p12Data: Data,
        password: String
    ) -> SyncOutcome {
        let preview = LCCertificateDiagnostics.preview(p12Data: p12Data, password: password)
        guard preview.isValid else {
            return SyncOutcome(
                synced: false,
                teamID: preview.teamID,
                expiresAt: nil,
                fingerprint: nil,
                replacedPrevious: false,
                message: preview.errorMessage ?? "PKCS#12 validation failed."
            )
        }
        let expectedTeam = LCSharedUtils.teamIdentifier()
        if let teamID = preview.teamID, let expectedTeam, teamID != expectedTeam {
            return SyncOutcome(
                synced: false,
                teamID: teamID,
                expiresAt: preview.expiresAt,
                fingerprint: preview.fingerprint,
                replacedPrevious: false,
                message: "Certificate team \(teamID) does not match LiveContainer's team \(expectedTeam). A cross-team certificate cannot replace the installed app's signature."
            )
        }

        let previousFingerprint = currentHostCertificateFingerprint()
        let replaced = previousFingerprint != nil && previousFingerprint != preview.fingerprint

        LCSharedUtils.saveCertificateData(p12Data, password: password)
        if LCUtils.certificateData() != nil {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "LCSelfSignerLastCertSyncAt")
            let suffix = replaced
                ? " Signing certificate changed; guest apps will re-sign on next launch. If LiveContainer itself must be re-signed, refresh it now."
                : ""
            return SyncOutcome(
                synced: true,
                teamID: preview.teamID,
                expiresAt: preview.expiresAt,
                fingerprint: preview.fingerprint,
                replacedPrevious: replaced,
                message: "Synced signing certificate to LiveContainer host Keychain (JIT-less, Modules & Studio ready)." + suffix
            )
        }

        return SyncOutcome(
            synced: false,
            teamID: preview.teamID,
            expiresAt: preview.expiresAt,
            fingerprint: preview.fingerprint,
            replacedPrevious: false,
            message: "Failed to persist signing certificate into LiveContainer host Keychain."
        )
    }

    @MainActor
    static func currentHostCertificateSummary() -> (present: Bool, teamID: String?, expiresAt: Date?) {
        guard let data = LCUtils.certificateData(),
              let password = LCSharedUtils.certificatePassword() else {
            return (false, nil, nil)
        }
        let preview = LCCertificateDiagnostics.preview(p12Data: data, password: password)
        guard preview.isValid else {
            return (false, nil, nil)
        }
        return (true, preview.teamID, preview.expiresAt)
    }

    @MainActor
    static func currentHostCertificateFingerprint() -> String? {
        guard let data = LCUtils.certificateData(),
              let password = LCSharedUtils.certificatePassword() else {
            return nil
        }
        let preview = LCCertificateDiagnostics.preview(p12Data: data, password: password)
        return preview.isValid ? preview.fingerprint : nil
    }

    @MainActor
    static func currentHostCertificateSummary() -> (present: Bool, teamID: String?, expiresAt: Date?) {
        guard let data = LCUtils.certificateData(),
              let password = LCSharedUtils.certificatePassword() else {
            return (false, nil, nil)
        }
        guard (try? LiveContainerSwiftUI.PKCS12Parser.identity(with: data, password: password)) != nil else {
            return (false, nil, nil)
        }
        let teamID = LCUtils.getCertTeamId(withKeyData: data, password: password)
        let expiry = (try? SideSign.KeyStore(p12Data: data, password: password))?.certificate.notAfter
        return (true, teamID, expiry)
    }
}
