//
//  LCSelfSignerIntents.swift
//  LiveContainerSwiftUI
//
//  iOS 27 App Intents and App Shortcuts for background/long-running self-signing
//  refresh and Developer Disk Image Location Simulation.
//

import AppIntents
import Foundation

// MARK: - App Intents Package Registration

public struct LiveContainerSwiftUIAppIntentsPackage: AppIntentsPackage {}

// MARK: - Localized Intent Error Wrapper

struct LCSelfSignerIntentError: LocalizedError, CustomLocalizedStringResourceConvertible, Sendable {
    let message: String

    init(message: String) {
        self.message = LCSelfSignerKeychain.scrubSensitiveTokens(message)
    }

    var errorDescription: String? {
        message
    }

    var localizedStringResource: LocalizedStringResource {
        LocalizedStringResource("\(message)")
    }

    static func mapped(from error: Error) -> any Error {
        if let signerError = error as? LCSelfSignerError {
            switch signerError {
            case .notSignedIn:
                return AppIntentError.UserActionRequired.signin
            default:
                return LCSelfSignerIntentError(message: signerError.localizedDescription)
            }
        }
        if error is CancellationError {
            return error
        }
        return LCSelfSignerIntentError(message: error.localizedDescription)
    }
}

// MARK: - Refresh LiveContainer Intent

struct RefreshLiveContainerIntent: AppIntent, LongRunningIntent, CancellableIntent {
    static let title: LocalizedStringResource = "Refresh LiveContainer"
    static let description = IntentDescription(
        "Refreshes LiveContainer's signing profile and certificate over the local loopback tunnel."
    )
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        progress.totalUnitCount = 100
        progress.completedUnitCount = 0
        progress.localizedDescription = String(localized: "Refreshing LiveContainer…")

        do {
            let summary = try await performBackgroundTask(options: []) {
                await LCSelfSignerManager.shared.ensureInitializedForBackgroundIntent()
                return try await LCSelfSignerManager.shared.refreshSelf { fraction, status in
                    let clamped = max(0, min(100, Int64((fraction * 100.0).rounded())))
                    self.progress.completedUnitCount = clamped
                    self.progress.localizedAdditionalDescription = status
                }
            } onCancel: { _ in
                Task { @MainActor in
                    await LCSelfSignerManager.shared.cancelActiveRefreshAndStopLoopback()
                }
            }

            progress.completedUnitCount = 100
            if let firstFailure = summary.failedItems.values.first, summary.refreshedBundleIDs.isEmpty {
                throw LCSelfSignerIntentError(message: firstFailure)
            }

            let durationSeconds = Int(summary.durationSeconds.rounded())
            return .result(
                dialog: "Refreshed LiveContainer in \(durationSeconds) seconds."
            )
        } catch {
            throw LCSelfSignerIntentError.mapped(from: error)
        }
    }
}

// MARK: - Refresh All Sideloaded Apps Intent

struct RefreshAllSideloadedAppsIntent: AppIntent, LongRunningIntent, CancellableIntent {
    static let title: LocalizedStringResource = "Refresh All Sideloaded Apps"
    static let description = IntentDescription(
        "Refreshes LiveContainer and all tracked sideloaded apps over the local loopback tunnel."
    )
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        progress.totalUnitCount = 100
        progress.completedUnitCount = 0
        progress.localizedDescription = String(localized: "Refreshing Sideloaded Apps…")

        do {
            let summary = try await performBackgroundTask(options: []) {
                await LCSelfSignerManager.shared.ensureInitializedForBackgroundIntent()
                return try await LCSelfSignerManager.shared.refreshAll { fraction, status in
                    let clamped = max(0, min(100, Int64((fraction * 100.0).rounded())))
                    self.progress.completedUnitCount = clamped
                    self.progress.localizedAdditionalDescription = status
                }
            } onCancel: { _ in
                Task { @MainActor in
                    await LCSelfSignerManager.shared.cancelActiveRefreshAndStopLoopback()
                }
            }

            progress.completedUnitCount = 100
            let refreshedCount = summary.refreshedBundleIDs.count
            let failedCount = summary.failedItems.count

            if refreshedCount == 0, let firstFailure = summary.failedItems.values.first {
                throw LCSelfSignerIntentError(message: firstFailure)
            }
            if failedCount > 0 {
                return .result(
                    dialog: "Refreshed \(refreshedCount) apps with \(failedCount) failures."
                )
            }
            return .result(
                dialog: "Refreshed \(refreshedCount) apps."
            )
        } catch {
            throw LCSelfSignerIntentError.mapped(from: error)
        }
    }
}

// MARK: - Set Simulated Location Intent

struct SetSimulatedLocationIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Simulated Location"
    static let description = IntentDescription(
        "Simulates GPS coordinates on this device using the mounted Developer Disk Image."
    )
    static var supportedModes: IntentModes { .background }
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    @Parameter(title: "Latitude")
    var latitude: Double

    @Parameter(title: "Longitude")
    var longitude: Double

    @Parameter(title: "Label")
    var label: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Simulate location at \(\.$latitude), \(\.$longitude)") {
            \.$label
        }
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            await LCSelfSignerManager.shared.ensureInitializedForBackgroundIntent()
            let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedLabel = (cleanLabel?.isEmpty == false) ? cleanLabel : nil

            try await LCSelfSignerManager.shared.setSimulatedLocation(
                latitude: latitude,
                longitude: longitude,
                label: resolvedLabel
            )

            let coordText = String(format: "%.4f, %.4f", latitude, longitude)
            if let resolvedLabel {
                return .result(dialog: "Simulating location at \(resolvedLabel) (\(coordText)).")
            }
            return .result(dialog: "Simulating location at \(coordText).")
        } catch {
            throw LCSelfSignerIntentError.mapped(from: error)
        }
    }
}

// MARK: - Clear Simulated Location Intent

struct ClearSimulatedLocationIntent: AppIntent {
    static let title: LocalizedStringResource = "Clear Simulated Location"
    static let description = IntentDescription(
        "Stops GPS location simulation and restores the device's real location."
    )
    static var supportedModes: IntentModes { .background }
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        do {
            await LCSelfSignerManager.shared.ensureInitializedForBackgroundIntent()
            try await LCSelfSignerManager.shared.clearSimulatedLocation()
            return .result(dialog: "Cleared simulated location.")
        } catch {
            throw LCSelfSignerIntentError.mapped(from: error)
        }
    }
}

// MARK: - App Shortcuts Provider

struct LCSelfSignerAppShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RefreshLiveContainerIntent(),
            phrases: [
                "Refresh \(.applicationName)",
                "Resign \(.applicationName)"
            ],
            shortTitle: "Refresh LiveContainer",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: RefreshAllSideloadedAppsIntent(),
            phrases: [
                "Refresh all apps in \(.applicationName)",
                "Refresh sideloaded apps in \(.applicationName)"
            ],
            shortTitle: "Refresh All Apps",
            systemImageName: "arrow.clockwise.circle"
        )
        AppShortcut(
            intent: ClearSimulatedLocationIntent(),
            phrases: [
                "Clear simulated location in \(.applicationName)",
                "Stop location simulation in \(.applicationName)"
            ],
            shortTitle: "Clear Location",
            systemImageName: "location.slash"
        )
    }
}
