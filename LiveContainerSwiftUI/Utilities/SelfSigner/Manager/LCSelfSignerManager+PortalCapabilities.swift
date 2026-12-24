//
//  LCSelfSignerManager+PortalCapabilities.swift
//  LiveContainerSwiftUI
//

import Foundation

extension LCSelfSignerManager {
    /// Enables recommended Apple Developer Portal capabilities on the given
    /// App ID and reports which ones Apple accepted. A refresh/re-sign is still
    /// required so the newly issued provisioning profile is embedded.
    @MainActor
    func enablePortalCapabilities(
        bundleID: String,
        capabilities: [LCPortalCapability] = LCPortalCapability.recommended
    ) async throws -> [LCPortalCapabilityResult] {
        guard let account = activeAccount else {
            throw LCSelfSignerError.notSignedIn
        }
        let team = try Self.makePortalTeam(from: account)
        beginBusy("Enabling portal capabilities…", progress: 0.35)
        defer { endBusy() }
        let session = try await LCSelfSignerAuthService.shared.loadValidSession(
            accountID: account.id,
            settings: settings,
            appleID: account.appleID
        )
        let results = try await LCSelfSignerPortalCapabilities.enable(
            capabilities: capabilities,
            bundleID: bundleID,
            team: team,
            session: session
        )
        let enabled = results.filter(\.enabled).count
        lastNotice = "Enabled \(enabled)/\(results.count) portal capabilities for \(bundleID). Refresh LiveContainer to embed the updated provisioning profile, then verify in JIT-less Diagnose."
        try? await reloadPortalMetadata()
        return results
    }
}
