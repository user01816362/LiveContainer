//
//  LCSelfSignerPortalCapabilities.swift
//  LiveContainerSwiftUI
//
//  Enables Apple Developer Portal capabilities (App ID features) through
//  SideSign's DeveloperPortal API, then verifies the flags Apple returns.
//
//  Apple TN3125: a provisioning profile is an allowlist; enabling a capability
//  only affects profiles issued *after* the change, so LiveContainer must be
//  refreshed/re-signed with the new profile before the entitlement is active.
//

import Foundation
import SideSign

enum LCPortalCapability: String, CaseIterable, Identifiable, Sendable {
    case increasedMemoryLimit
    case extendedVirtualAddressing
    case increasedDebuggingMemoryLimit
    case appGroups
    case interAppAudio
    case gameCenter
    case inAppPurchase

    var id: String { rawValue }

    var feature: SideSign.Feature {
        switch self {
        case .increasedMemoryLimit: return .increasedMemoryLimit
        case .extendedVirtualAddressing: return .extendedVirtualAddressing
        case .increasedDebuggingMemoryLimit: return .increasedDebuggingMemoryLimit
        case .appGroups: return .appGroups
        case .interAppAudio: return .interAppAudio
        case .gameCenter: return .gameCenter
        case .inAppPurchase: return .inAppPurchase
        }
    }

    var displayName: String {
        switch self {
        case .increasedMemoryLimit: "Increased Memory Limit"
        case .extendedVirtualAddressing: "Extended Virtual Addressing"
        case .increasedDebuggingMemoryLimit: "Increased Debugging Memory Limit"
        case .appGroups: "App Groups"
        case .interAppAudio: "Inter-App Audio"
        case .gameCenter: "Game Center"
        case .inAppPurchase: "In-App Purchase"
        }
    }

    /// Capabilities LiveContainer benefits from and free teams can usually enable.
    static let recommended: [LCPortalCapability] = [
        .increasedMemoryLimit,
        .extendedVirtualAddressing,
        .increasedDebuggingMemoryLimit,
        .appGroups
    ]
}

struct LCPortalCapabilityResult: Sendable, Identifiable {
    let capability: LCPortalCapability
    let enabled: Bool
    let message: String?

    var id: String { capability.rawValue }
}

enum LCSelfSignerPortalCapabilities {
    /// Enables capabilities one at a time so one Apple refusal never blocks
    /// the others, and confirms each flag from the App ID Apple returns.
    static func enable(
        capabilities: [LCPortalCapability],
        bundleID: String,
        team: SideSign.Team,
        session: SideSign.Session
    ) async throws -> [LCPortalCapabilityResult] {
        let cleanedBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedBundleID.isEmpty else {
            throw LCSelfSignerError.portalError("Bundle identifier cannot be empty.")
        }

        let appIDs: [SideSign.AppID]
        do {
            appIDs = try await SideSign.DeveloperPortal.shared.fetchAppIDs(for: team, session: session)
        } catch {
            throw LCSelfSignerError.portalError(
                LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
            )
        }

        let appID: SideSign.AppID
        if let existing = appIDs.first(where: {
            $0.bundleIdentifier.caseInsensitiveCompare(cleanedBundleID) == .orderedSame
        }) {
            appID = existing
        } else {
            do {
                appID = try await SideSign.DeveloperPortal.shared.addAppID(
                    withName: "LiveContainer",
                    bundleIdentifier: cleanedBundleID,
                    team: team,
                    session: session
                )
            } catch {
                throw LCSelfSignerError.portalError(
                    LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                )
            }
        }

        var results: [LCPortalCapabilityResult] = []
        for capability in capabilities {
            var candidate = appID
            candidate.features[capability.feature] = "true"
            do {
                let updated = try await SideSign.DeveloperPortal.shared.updateAppID(
                    candidate, team: team, session: session
                )
                let returnedFlag = updated.features[capability.feature]?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let confirmed = returnedFlag != "false"
                results.append(LCPortalCapabilityResult(
                    capability: capability,
                    enabled: confirmed,
                    message: confirmed ? nil : "Apple did not confirm \(capability.displayName) on the App ID."
                ))
            } catch {
                results.append(LCPortalCapabilityResult(
                    capability: capability,
                    enabled: false,
                    message: LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                ))
            }
        }
        return results
    }
}
