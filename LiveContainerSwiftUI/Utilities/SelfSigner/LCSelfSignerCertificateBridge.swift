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
        let message: String
    }

    /// Validates a PKCS#12 payload via LiveContainer's native `PKCS12Parser` and `LCUtils`
    /// and writes it into LiveContainer's host signing Keychain (`LCSharedUtils.saveCertificateData`).
    @MainActor
    @discardableResult
    static func syncToLiveContainerHostKeychain(
        p12Data: Data,
        password: String
    ) -> SyncOutcome {
        do {
            _ = try LiveContainerSwiftUI.PKCS12Parser.identity(with: p12Data, password: password)
        } catch {
            return SyncOutcome(
                synced: false,
                teamID: nil,
                expiresAt: nil,
                message: "PKCS#12 validation failed: \(error.localizedDescription)"
            )
        }

        let teamID = LCUtils.getCertTeamId(withKeyData: p12Data, password: password)
        let expiry = (try? SideSign.KeyStore(p12Data: p12Data, password: password))?.certificate.notAfter

        LCSharedUtils.saveCertificateData(p12Data, password: password)
        if LCUtils.certificateData() != nil {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "LCSelfSignerLastCertSyncAt")
            return SyncOutcome(
                synced: true,
                teamID: teamID,
                expiresAt: expiry,
                message: "Synced signing certificate to LiveContainer host Keychain (JIT-less, Modules & Studio ready)."
            )
        }

        return SyncOutcome(
            synced: false,
            teamID: teamID,
            expiresAt: expiry,
            message: "Failed to persist signing certificate into LiveContainer host Keychain."
        )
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
