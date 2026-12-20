//
//  LCStudioBuildManager.swift
//  LiveContainerSwiftUI
//
//  `@MainActor @Observable` `LCStudioBuildManager` state, initialization,
//  per-project build settings persistence, diagnostics queries, and
//  `LCAgentBuildBridge` conformance.
//

import Foundation
import Observation

// MARK: - Studio Build Manager

@MainActor
@Observable
final class LCStudioBuildManager: LCAgentBuildBridge {
    static let shared = LCStudioBuildManager()

    var isBuilding = false
    var buildStatus = ""
    var currentPhaseProgress: Double = 0
    var lastBuildByProject: [String: LCStudioBuildResult] = [:]
    private(set) var buildHistory: [LCStudioBuildResult] = []
    private(set) var toolchainAvailability: LCStudioToolchainAvailability
    @ObservationIgnored var activeBuildTask: Task<LCStudioBuildResult, Never>?
    @ObservationIgnored private static let maxBuildHistoryCount = 25

    private init() {
        self.toolchainAvailability = LCStudioToolchainAvailability.detect()

        // Register asynchronously as LCAgentSessionManager's buildBridge to avoid any singleton init cycle.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if LCAgentSessionManager.shared.buildBridge == nil {
                LCAgentSessionManager.shared.buildBridge = self
            }
        }
    }

    func refreshToolchainAvailability() {
        toolchainAvailability = LCStudioToolchainAvailability.detect()
    }

    func recordBuildHistory(_ result: LCStudioBuildResult) {
        buildHistory.insert(result, at: 0)
        if buildHistory.count > Self.maxBuildHistoryCount {
            buildHistory.removeLast(buildHistory.count - Self.maxBuildHistoryCount)
        }
    }

    // MARK: - Per-Project Build Settings Persistence

    private static let settingsFilename = "build-settings.json"

    func loadSettings(for projectId: String) -> LCStudioBuildSettings {
        let settingsURL = LCStudioProjectStore.projectDirectory(id: projectId)
            .appendingPathComponent(Self.settingsFilename)
        if let data = try? Data(contentsOf: settingsURL),
           var decoded = try? JSONDecoder().decode(LCStudioBuildSettings.self, from: data) {
            let legacyToken = LCAgentKeychain.sanitizeSecret(decoded.remoteBuilderToken)
            if !legacyToken.isEmpty {
                try? LCAgentKeychain.saveRemoteBuilderToken(legacyToken, for: projectId)
                decoded.remoteBuilderToken = ""
                saveSettings(decoded, for: projectId)
            }
            return decoded
        }

        let project = LCStudioProjectStore.loadProject(id: projectId)
        let defaultSDK = LCSDKManager.shared.defaultSDKVersion
        var settings = LCStudioBuildSettings()
        if let projectSDK = project?.sdkVersion.trimmingCharacters(in: .whitespacesAndNewlines),
           !projectSDK.isEmpty {
            settings.sdkVersion = projectSDK
        } else if !defaultSDK.isEmpty {
            settings.sdkVersion = defaultSDK
        }
        if let projectMin = project?.minimumIOSVersion.trimmingCharacters(in: .whitespacesAndNewlines),
           !projectMin.isEmpty {
            settings.minimumIOSVersion = projectMin
        }
        return settings
    }

    func saveSettings(
        _ settings: LCStudioBuildSettings,
        for projectId: String,
        remoteToken: String? = nil
    ) {
        if let remoteToken {
            try? LCAgentKeychain.saveRemoteBuilderToken(remoteToken, for: projectId)
        } else {
            let inlineToken = LCAgentKeychain.sanitizeSecret(settings.remoteBuilderToken)
            if !inlineToken.isEmpty {
                try? LCAgentKeychain.saveRemoteBuilderToken(inlineToken, for: projectId)
            }
        }

        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
        guard FileManager.default.fileExists(atPath: projectDir.path) else { return }

        var scrubbed = settings
        scrubbed.remoteBuilderToken = ""

        let settingsURL = projectDir.appendingPathComponent(Self.settingsFilename)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(scrubbed) {
            try? data.write(to: settingsURL, options: .atomic)
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
        }
    }

    func testRemoteBuilderConnection(
        settings: LCStudioBuildSettings,
        projectId: String,
        tokenOverride: String? = nil
    ) async throws -> LCRemoteBuilderTestResult {
        try await LCRemoteBuilderAdapter.testConnection(
            settings: settings,
            projectId: projectId,
            tokenOverride: tokenOverride
        )
    }

    // MARK: - Diagnostics Queries

    func diagnostics(for projectId: String, filePath: String? = nil) -> [LCStudioDiagnostic] {
        guard let result = lastBuildByProject[projectId] else {
            return []
        }
        guard let filePath else {
            return result.diagnostics
        }
        let target = Self.normalizeRelativeFilterPath(filePath)
        guard !target.isEmpty else {
            return result.diagnostics
        }
        return result.diagnostics.filter { diag in
            guard let diagPath = diag.filePath else { return false }
            let normalized = Self.normalizeRelativeFilterPath(diagPath)
            return normalized == target || normalized.hasSuffix("/\(target)")
        }
    }

    // MARK: - LCAgentBuildBridge Conformance

    func buildProject(projectId: String, configuration: String) async throws -> String {
        let normalizedConfig = configuration.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let optOverride = normalizedConfig.contains("release") ? "release" : "debug"
        let result = await performBuild(
            projectId: projectId,
            launchMode: .buildOnly,
            optimizationOverride: optOverride
        )

        var lines: [String] = [
            result.summaryText,
            "Backend: \(result.backendUsed) | SDK: iOS \(result.sdkVersion) (min iOS \(result.minimumIOSVersion))",
        ]
        if let appPath = result.outputAppPath {
            lines.append("App Bundle: \(appPath)")
        }
        if let dylibPath = result.outputDylibPath {
            lines.append("Module Dylib: \(dylibPath)")
        }
        if !result.diagnostics.isEmpty {
            lines.append("Diagnostics (\(result.errorCount) error(s), \(result.warningCount) warning(s)):")
            for diag in result.diagnostics.prefix(30) {
                let loc = diag.locationText.map { "\($0): " } ?? ""
                lines.append("  [\(diag.severity.rawValue)] \(loc)\(diag.message)")
            }
            if result.diagnostics.count > 30 {
                lines.append("  … and \(result.diagnostics.count - 30) more diagnostic(s).")
            }
        }
        return lines.joined(separator: "\n")
    }

    @_disfavoredOverload
    func exportIPA(projectId: String) async throws -> String {
        let ipaURL: URL = try await exportIPA(projectId: projectId)
        return "Exported standalone IPA (verified pristine MH_EXECUTE) to \(ipaURL.path)"
    }

    private nonisolated static func normalizeRelativeFilterPath(_ path: String) -> String {
        var clean = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while clean.hasPrefix("./") {
            clean = String(clean.dropFirst(2))
        }
        return clean
    }
}
