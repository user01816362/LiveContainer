//  LCAgentProviderProfile.swift
//  LiveContainerSwiftUI
//
//  Named, isolated account/endpoint configuration layered over the fixed
//  LCAgentProviderKind protocol enum. Multiple profiles can share one kind
//  (e.g. two OpenAI accounts) without sharing keys, models or headers.

import Foundation

struct LCAgentProviderProfile: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var label: String
    var kind: LCAgentProviderKind
    var baseURL: String
    var wireFormat: LCAgentWireFormat
    var authMode: LCAgentAuthMode
    var authHeaderName: String
    var modelID: String
    var oauthAccount: String
    var extraHeaders: [LCAgentExtraHeader]

    static func builtinID(for kind: LCAgentProviderKind) -> String {
        "builtin.\(kind.rawValue)"
    }

    var isBuiltin: Bool { id.hasPrefix("builtin.") }

    var displayName: String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? kind.displayName : trimmed
    }

    /// Built-in profiles keep the legacy `apikey.<kind>` account so existing
    /// secrets migrate without user action. User profiles get unique accounts.
    var keychainAPIKeyAccount: String {
        isBuiltin ? "apikey.\(kind.rawValue)" : "apikey.profile.\(id)"
    }

    var keychainOAuthAccount: String {
        if isBuiltin, kind == .custom { return "custom" }
        return "oauth.profile.\(id)"
    }

    /// Writes this profile's resolved settings into a config so all downstream
    /// streaming, discovery and UI code sees a consistent active provider.
    func apply(to config: inout LCAgentProviderConfig) {
        config.activeProfileID = id
        config.activeProfileLabel = displayName
        config.activeProvider = kind
        config.selectedModelByProvider[config.profileKey] = modelID
        config.extraHeadersByProvider[config.profileKey] = extraHeaders
        switch kind {
        case .custom:
            config.customBaseURL = baseURL
            config.customWireFormat = wireFormat
            config.customAuthMode = authMode
            config.customAuthHeaderName = authHeaderName
            config.customProviderLabel = label
        case .azureOpenAI:
            config.azureEndpointURL = baseURL
            config.azureAuthMode = authMode
        case .awsBedrock:
            config.awsAuthMode = authMode
        default:
            break
        }
    }

    static func make(
        label: String,
        kind: LCAgentProviderKind,
        baseURL: String = "",
        wireFormat: LCAgentWireFormat? = nil,
        authMode: LCAgentAuthMode? = nil,
        authHeaderName: String = "",
        modelID: String = ""
    ) -> LCAgentProviderProfile {
        let id = UUID().uuidString
        var config = LCAgentProviderConfig()
        config.activeProvider = kind
        let format = wireFormat ?? (kind == .custom ? .openAIChat : kind.defaultWireFormat)
        let mode = authMode ?? effectiveAuthMode(for: kind, config: config)
        return LCAgentProviderProfile(
            id: id,
            label: label.trimmingCharacters(in: .whitespacesAndNewlines),
            kind: kind,
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            wireFormat: format,
            authMode: mode,
            authHeaderName: authHeaderName,
            modelID: modelID.trimmingCharacters(in: .whitespacesAndNewlines),
            oauthAccount: "oauth.profile.\(id)",
            extraHeaders: []
        )
    }

    private static func effectiveAuthMode(
        for kind: LCAgentProviderKind,
        config: LCAgentProviderConfig
    ) -> LCAgentAuthMode {
        switch kind {
        case .anthropic: return .xAPIKey
        case .openAI, .deepSeek, .openRouter, .xAI, .groq, .mistral: return .bearer
        case .gemini: return .customHeader
        case .awsBedrock: return config.awsAuthMode
        case .azureOpenAI: return config.azureAuthMode
        case .appleFoundationModels: return .none
        case .custom: return config.customAuthMode
        }
    }
}
