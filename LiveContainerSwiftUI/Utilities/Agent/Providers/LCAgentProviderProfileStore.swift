//  LCAgentProviderProfileStore.swift
//  LiveContainerSwiftUI
//
//  Persistence and CRUD for named provider profiles. Profiles are data, so
//  adding an account or endpoint never requires a code change or rebuild.

import Foundation

@MainActor
final class LCAgentProviderProfileStore: ObservableObject {
    static let shared = LCAgentProviderProfileStore()

    @Published private(set) var profiles: [LCAgentProviderProfile] = []
    @Published private(set) var activeProfileID: String = LCAgentProviderProfile.builtinID(for: .anthropic)

    private let storageURL: URL = LCPath.agentDataPath
        .appendingPathComponent("provider-profiles.json")

    init() {
        load()
    }

    var activeProfile: LCAgentProviderProfile? {
        profiles.first { $0.id == activeProfileID } ?? profiles.first
    }

    func profile(id: String) -> LCAgentProviderProfile? {
        profiles.first { $0.id == id }
    }

    func displayName(for config: LCAgentProviderConfig) -> String {
        profile(id: config.activeProfileID ?? activeProfileID)?.displayName ?? config.activeProvider.displayName
    }

    /// Seeds one built-in profile per known kind from the current config, then
    /// one profile for each custom provider the user creates.
    func load(from config: LCAgentProviderConfig = LCAgentSessionManager.loadConfigFromDisk()) {
        if let data = try? Data(contentsOf: storageURL),
           let decoded = try? JSONDecoder().decode(ProfileFile.self, from: data),
           !decoded.profiles.isEmpty {
            profiles = decoded.profiles
            activeProfileID = decoded.activeProfileID
            if profile(id: activeProfileID) == nil {
                activeProfileID = profiles[0].id
            }
            return
        }
        profiles = Self.seedProfiles(from: config)
        activeProfileID = config.activeProfileID ?? LCAgentProviderProfile.builtinID(for: config.activeProvider)
        if profile(id: activeProfileID) == nil {
            activeProfileID = LCAgentProviderProfile.builtinID(for: config.activeProvider)
        }
        persist()
    }

    @discardableResult
    func select(id: String) -> LCAgentProviderConfig? {
        guard let profile = profile(id: id) else { return nil }
        activeProfileID = profile.id
        persist()
        var config = LCAgentSessionManager.loadConfigFromDisk()
        profile.apply(to: &config)
        return config
    }

    func upsert(_ profile: LCAgentProviderProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        persist()
    }

    func delete(id: String) -> LCAgentProviderConfig? {
        guard profiles.count > 1, let index = profiles.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        profiles.remove(at: index)
        if activeProfileID == id {
            activeProfileID = profiles[0].id
        }
        persist()
        return select(id: activeProfileID)
    }

    private func persist() {
        let file = ProfileFile(profiles: profiles, activeProfileID: activeProfileID)
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? FileManager.default.createDirectory(
            at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try? data.write(to: storageURL, options: .atomic)
    }

    private struct ProfileFile: Codable {
        var profiles: [LCAgentProviderProfile]
        var activeProfileID: String
    }

    private static func seedProfiles(from config: LCAgentProviderConfig) -> [LCAgentProviderProfile] {
        LCAgentProviderKind.allCases.map { kind in
            var sample = config
            sample.activeProvider = kind
            let isCustom = kind == .custom
            return LCAgentProviderProfile(
                id: LCAgentProviderProfile.builtinID(for: kind),
                label: isCustom
                    ? (config.customProviderLabel.isEmpty ? kind.displayName : config.customProviderLabel)
                    : kind.displayName,
                kind: kind,
                baseURL: isCustom
                    ? config.customBaseURL
                    : (kind == .azureOpenAI ? config.azureEndpointURL : ""),
                wireFormat: isCustom ? config.customWireFormat : sample.activeWireFormat,
                authMode: sample.effectiveAuthMode,
                authHeaderName: isCustom ? config.customAuthHeaderName : sample.resolvedAuthHeaderName(),
                modelID: config.selectedModelByProvider[kind.rawValue] ?? kind.defaultModelID,
                oauthAccount: isCustom ? "custom" : "oauth.profile.builtin.\(kind.rawValue)",
                extraHeaders: config.extraHeadersByProvider[kind.rawValue] ?? []
            )
        }
    }
}
