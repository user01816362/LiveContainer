//
//  SelfSignerAppIntents.swift
//  LiveContainer
//
//  Main-target App Intents and App Shortcuts for headless background app refresh
//  and Location Simulation. Intentionally avoids UIKit/SwiftUI/LiveContainerSwiftUI
//  imports so main.c's pre-UIKit preload sequence stays intact.
//

import AppIntents
import Darwin
import Foundation

// MARK: - Localized Intent Errors

private enum SelfSignerAppIntentError: Error, CustomLocalizedStringResourceConvertible, Sendable {
    case classicGuestAppRunning
    case bridgeUnavailable
    case invalidCoordinates
    case operationFailed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .classicGuestAppRunning:
            "LiveContainer is currently running a Classic guest app. Close the guest app first, then run this shortcut again."
        case .bridgeUnavailable:
            "LiveContainer's Self-Signer service is currently unavailable. Open LiveContainer and try again."
        case .invalidCoordinates:
            "Coordinates out of range. Latitude must be between -90 and 90, and longitude must be between -180 and 180."
        case .operationFailed(let detail):
            "\(detail)"
        }
    }
}

// MARK: - Dynamic Runtime Bridge Client

private struct SelfSignerBridgeResult: Sendable {
    let refreshedCount: Int
    let failedCount: Int
    let durationSeconds: Double
}

private final class SelfSignerBridgeInvocationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<SelfSignerBridgeResult, Error>?
    private let onProgress: (@Sendable (Double, String) -> Void)?

    init(
        continuation: CheckedContinuation<SelfSignerBridgeResult, Error>,
        onProgress: (@Sendable (Double, String) -> Void)?
    ) {
        self.continuation = continuation
        self.onProgress = onProgress
    }

    func reportProgress(fraction: Double, status: String) {
        onProgress?(fraction, status)
    }

    func complete(
        succeeded: Bool,
        refreshedCount: Int,
        failedCount: Int,
        durationSeconds: Double,
        errorCode: String?,
        message: String?
    ) {
        lock.lock()
        let activeContinuation = continuation
        continuation = nil
        lock.unlock()

        guard let activeContinuation else { return }

        if succeeded {
            activeContinuation.resume(
                returning: SelfSignerBridgeResult(
                    refreshedCount: refreshedCount,
                    failedCount: failedCount,
                    durationSeconds: durationSeconds
                )
            )
            return
        }

        switch errorCode {
        case "signin":
            activeContinuation.resume(throwing: AppIntentError.UserActionRequired.signin)
        case "cancelled":
            activeContinuation.resume(throwing: CancellationError())
        default:
            let detail = (message?.isEmpty == false)
                ? message!
                : "Self-Signer operation failed."
            activeContinuation.resume(throwing: SelfSignerAppIntentError.operationFailed(detail))
        }
    }
}

private enum SelfSignerIntentBridgeClient {
    private static let frameworkPath = "@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI"

    private typealias ProgressCallback = @convention(c) (
        UnsafeMutableRawPointer?,
        Double,
        UnsafePointer<CChar>?
    ) -> Void

    private typealias CompleteCallback = @convention(c) (
        UnsafeMutableRawPointer?,
        Bool,
        CInt,
        CInt,
        Double,
        UnsafePointer<CChar>?,
        UnsafePointer<CChar>?
    ) -> Void

    private typealias ExecuteFunction = @convention(c) (
        UnsafePointer<CChar>,
        Double,
        Double,
        UnsafePointer<CChar>?,
        UnsafeMutableRawPointer?,
        ProgressCallback?,
        CompleteCallback?
    ) -> Void

    private typealias CancelFunction = @convention(c) () -> Void

    private static func resolveSymbols() throws -> (execute: ExecuteFunction, cancel: CancelFunction) {
        guard let handle = dlopen(frameworkPath, RTLD_NOLOAD) else {
            throw SelfSignerAppIntentError.classicGuestAppRunning
        }
        defer { dlclose(handle) }

        guard let executeSym = dlsym(handle, "LCSelfSignerIntentExecute"),
              let cancelSym = dlsym(handle, "LCSelfSignerIntentCancel") else {
            throw SelfSignerAppIntentError.bridgeUnavailable
        }

        let executeFn = unsafeBitCast(executeSym, to: ExecuteFunction.self)
        let cancelFn = unsafeBitCast(cancelSym, to: CancelFunction.self)
        return (executeFn, cancelFn)
    }

    static func execute(
        action: String,
        latitude: Double = 0,
        longitude: Double = 0,
        label: String? = nil,
        onProgress: (@Sendable (Double, String) -> Void)? = nil
    ) async throws -> SelfSignerBridgeResult {
        let symbols = try resolveSymbols()

        return try await withCheckedThrowingContinuation { continuation in
            let box = SelfSignerBridgeInvocationBox(
                continuation: continuation,
                onProgress: onProgress
            )
            let rawContext = Unmanaged.passRetained(box).toOpaque()

            let progressTrampoline: ProgressCallback = { context, fraction, rawStatus in
                guard let context else { return }
                let invocationBox = Unmanaged<SelfSignerBridgeInvocationBox>
                    .fromOpaque(context)
                    .takeUnretainedValue()
                let status = rawStatus.map { String(cString: $0) } ?? ""
                invocationBox.reportProgress(fraction: fraction, status: status)
            }

            let completeTrampoline: CompleteCallback = { context, succeeded, refreshedCount, failedCount, durationSeconds, rawErrorCode, rawMessage in
                guard let context else { return }
                let invocationBox = Unmanaged<SelfSignerBridgeInvocationBox>
                    .fromOpaque(context)
                    .takeRetainedValue()
                let errorCode = rawErrorCode.map { String(cString: $0) }
                let message = rawMessage.map { String(cString: $0) }
                invocationBox.complete(
                    succeeded: succeeded,
                    refreshedCount: Int(refreshedCount),
                    failedCount: Int(failedCount),
                    durationSeconds: durationSeconds,
                    errorCode: errorCode,
                    message: message
                )
            }

            action.withCString { actionCStr in
                if let label {
                    label.withCString { labelCStr in
                        symbols.execute(
                            actionCStr,
                            latitude,
                            longitude,
                            labelCStr,
                            rawContext,
                            progressTrampoline,
                            completeTrampoline
                        )
                    }
                } else {
                    symbols.execute(
                        actionCStr,
                        latitude,
                        longitude,
                        nil,
                        rawContext,
                        progressTrampoline,
                        completeTrampoline
                    )
                }
            }
        }
    }

    static func cancelActive() {
        guard let handle = dlopen(frameworkPath, RTLD_NOLOAD) else { return }
        defer { dlclose(handle) }
        guard let cancelSym = dlsym(handle, "LCSelfSignerIntentCancel") else { return }
        let cancelFn = unsafeBitCast(cancelSym, to: CancelFunction.self)
        cancelFn()
    }
}

// MARK: - Refresh All Apps Intent

struct RefreshAllAppsIntent: AppIntent, LongRunningIntent, CancellableIntent {
    static let title: LocalizedStringResource = "Refresh All Apps"
    static let description = IntentDescription(
        "Refreshes LiveContainer and all tracked apps silently in the background."
    )
    static var supportedModes: IntentModes { .background }
    static var allowedExecutionTargets: IntentExecutionTargets { .main }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        progress.totalUnitCount = 100
        progress.completedUnitCount = 0
        progress.localizedDescription = String(localized: "Refreshing Apps…")

        let result = try await performBackgroundTask(options: []) {
            try await SelfSignerIntentBridgeClient.execute(action: "refresh-all") { fraction, status in
                let clamped = max(0, min(100, Int64((fraction * 100.0).rounded())))
                self.progress.completedUnitCount = clamped
                self.progress.localizedAdditionalDescription = status
            }
        } onCancel: { _ in
            SelfSignerIntentBridgeClient.cancelActive()
        }

        progress.completedUnitCount = 100

        let refreshedCount = result.refreshedCount
        let failedCount = result.failedCount
        let seconds = max(1, Int(result.durationSeconds.rounded()))

        if failedCount > 0 {
            return .result(
                dialog: IntentDialog(
                    full: "Refreshed ^[\(refreshedCount) app](inflect: true), with ^[\(failedCount) failure](inflect: true).",
                    supporting: "\(refreshedCount) refreshed, \(failedCount) failed"
                )
            )
        }

        return .result(
            dialog: IntentDialog(
                full: "Refreshed ^[\(refreshedCount) app](inflect: true) in ^[\(seconds) second](inflect: true).",
                supporting: "Refreshed ^[\(refreshedCount) app](inflect: true) (\(seconds)s)"
            )
        )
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
        guard latitude.isFinite, longitude.isFinite,
              (-90.0...90.0).contains(latitude),
              (-180.0...180.0).contains(longitude) else {
            throw SelfSignerAppIntentError.invalidCoordinates
        }

        let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedLabel = (cleanLabel?.isEmpty == false) ? cleanLabel : nil

        _ = try await SelfSignerIntentBridgeClient.execute(
            action: "set-location",
            latitude: latitude,
            longitude: longitude,
            label: resolvedLabel
        )

        let coordText = String(format: "%.4f, %.4f", latitude, longitude)
        if let resolvedLabel {
            return .result(
                dialog: IntentDialog(
                    full: "Simulating location at \(resolvedLabel) (\(coordText)).",
                    supporting: "Location set to \(resolvedLabel)"
                )
            )
        }
        return .result(
            dialog: IntentDialog(
                full: "Simulating location at \(coordText).",
                supporting: "Location set to \(coordText)"
            )
        )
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
        _ = try await SelfSignerIntentBridgeClient.execute(action: "clear-location")
        return .result(
            dialog: IntentDialog(
                full: "Cleared simulated location.",
                supporting: "Simulated location cleared"
            )
        )
    }
}

// MARK: - App Shortcuts Provider

struct LCSelfSignerAppShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: RefreshAllAppsIntent(),
            phrases: [
                "Refresh all apps in \(.applicationName)",
                "Refresh \(.applicationName)",
                "Resign \(.applicationName)"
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
