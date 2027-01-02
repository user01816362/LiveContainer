//
//  LCSelfSignerIntents.swift
//  LiveContainerSwiftUI
//
//  Runtime bridge invoked via C trampoline from LiveContainer's main-target
//  App Intents so background refresh and Location Simulation execute headlessly
//  without registering duplicate App Intents inside LiveContainerSwiftUI.
//

import Foundation
#if canImport(UIKit)
import UIKit
#endif

@objc(LCSelfSignerIntentBridge)
@MainActor
public final class LCSelfSignerIntentBridge: NSObject {
    private static var activeTasks: [UUID: Task<Void, Never>] = [:]

    @objc(executeAction:latitude:longitude:label:onProgress:onComplete:)
    public static func executeAction(
        _ action: String,
        latitude: Double,
        longitude: Double,
        label: String?,
        onProgress: @escaping @Sendable (Double, String) -> Void,
        onComplete: @escaping @Sendable (Bool, Int, Int, Double, String?, String?) -> Void
    ) {
        let taskID = UUID()
        let task = Task { @MainActor in
            let startedAt = Date()
            defer {
                activeTasks.removeValue(forKey: taskID)
                #if canImport(UIKit)
                if UIApplication.shared.applicationState == .background {
                    LCSelfSignerManager.shared.handleAppDidEnterBackground()
                }
                #endif
            }

            do {
                await LCSelfSignerManager.shared.ensureInitializedForBackgroundIntent()
                try Task.checkCancellation()

                switch action {
                case "refresh-all":
                    let summary = try await LCSelfSignerManager.shared.refreshAll { fraction, status in
                        onProgress(fraction, status)
                    }
                    let refreshedCount = summary.refreshedBundleIDs.count
                    let failedCount = summary.failedItems.count
                    if refreshedCount == 0, let firstFailure = summary.failedItems.values.first {
                        let scrubbed = LCSelfSignerKeychain.scrubSensitiveTokens(firstFailure)
                        onComplete(false, 0, failedCount, summary.durationSeconds, "error", scrubbed)
                    } else {
                        onComplete(true, refreshedCount, failedCount, summary.durationSeconds, nil, nil)
                    }

                case "set-location":
                    let cleanLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let resolvedLabel = (cleanLabel?.isEmpty == false) ? cleanLabel : nil
                    try await LCSelfSignerManager.shared.setSimulatedLocation(
                        latitude: latitude,
                        longitude: longitude,
                        label: resolvedLabel
                    )
                    let elapsed = Date().timeIntervalSince(startedAt)
                    onComplete(true, 0, 0, elapsed, nil, nil)

                case "clear-location":
                    try await LCSelfSignerManager.shared.clearSimulatedLocation()
                    let elapsed = Date().timeIntervalSince(startedAt)
                    onComplete(true, 0, 0, elapsed, nil, nil)

                default:
                    let elapsed = Date().timeIntervalSince(startedAt)
                    let scrubbed = LCSelfSignerKeychain.scrubSensitiveTokens(
                        "Unsupported Self-Signer shortcut action: \(action)"
                    )
                    onComplete(false, 0, 0, elapsed, "error", scrubbed)
                }
            } catch {
                let elapsed = Date().timeIntervalSince(startedAt)
                if let signerError = error as? LCSelfSignerError {
                    switch signerError {
                    case .notSignedIn, .sessionExpired:
                        onComplete(false, 0, 0, elapsed, "signin", nil)
                    case .authenticationCancelled:
                        onComplete(false, 0, 0, elapsed, "cancelled", nil)
                    default:
                        let scrubbed = LCSelfSignerKeychain.scrubSensitiveTokens(signerError.localizedDescription)
                        onComplete(false, 0, 0, elapsed, "error", scrubbed)
                    }
                } else if error is CancellationError {
                    onComplete(false, 0, 0, elapsed, "cancelled", nil)
                } else {
                    let scrubbed = LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription)
                    onComplete(false, 0, 0, elapsed, "error", scrubbed)
                }
            }
        }
        activeTasks[taskID] = task
    }

    @objc(cancelActive)
    public static func cancelActive() {
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
        Task { @MainActor in
            await LCSelfSignerManager.shared.cancelActiveRefreshAndStopLoopback()
        }
    }
}
