//  LCSelfSignerAutoRefreshScheduler.swift
//  LiveContainerSwiftUI
//
//  Opt-in scheduled self-refresh built on our existing refreshSelf pipeline.
//  Task identifiers are resolved from the installed BGTaskScheduler allowlist
//  so re-signing under a new bundle ID never leaves an invalid registration.

import BackgroundTasks
import Foundation
import os
import SwiftUI

@MainActor
final class LCSelfSignerAutoRefreshScheduler: ObservableObject {
    static let shared = LCSelfSignerAutoRefreshScheduler()

    private enum Keys {
        static let enabled = "LCAutoSelfRefreshEnabled"
        static let hours = "LCAutoSelfRefreshHours"
        static let lastRun = "LCAutoSelfRefreshLastRun"
        static let lastError = "LCAutoSelfRefreshLastError"
        static let activeRunID = "LCAutoSelfRefreshActiveRunID"
        static let needsConfirmation = "LCAutoSelfRefreshNeedsConfirmation"
    }

    private let defaults = LCUtils.appGroupUserDefault
    private var registered = false

    private init() {}

    var enabled: Bool {
        get { defaults.bool(forKey: Keys.enabled) }
        set {
            defaults.set(newValue, forKey: Keys.enabled)
            if newValue {
                defaults.removeObject(forKey: Keys.needsConfirmation)
                registerAndSchedule()
            } else {
                cancelScheduled()
            }
            objectWillChange.send()
        }
    }

    var intervalHours: Int {
        get {
            let raw = defaults.integer(forKey: Keys.hours)
            return (1...24).contains(raw) ? raw : 6
        }
        set {
            defaults.set(min(24, max(1, newValue)), forKey: Keys.hours)
            if enabled { scheduleNext() }
            objectWillChange.send()
        }
    }

    var lastRunAt: Date? { defaults.object(forKey: Keys.lastRun) as? Date }
    var lastError: String? { defaults.string(forKey: Keys.lastError) }
    var needsManualConfirmation: Bool { defaults.bool(forKey: Keys.needsConfirmation) }

    /// Resolves the two task IDs from Info.plist's installed allowlist.
    /// Never invent a team-qualified ID that the installed profile disallows.
    static func resolveTaskIdentifiers() -> (processing: String, watchdog: String)? {
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        // Re-signing can prefix the bundle ID (and therefore the wildcard task
        // ID) with a team or secondary-bundle prefix. Derive the two IDs from
        // the prefix actually installed rather than only accepting one literal.
        for entry in permitted where entry.hasSuffix(".bgtask.*") {
            let prefix = String(entry.dropLast(2)) // drop ".*"
            let processing = "\(prefix).autorefresh"
            let watchdog = "\(prefix).autorefresh.watchdog"
            return (processing, watchdog)
        }
        for processing in permitted where processing.hasSuffix(".autorefresh") {
            let watchdog = "\(processing).watchdog"
            if permitted.contains(watchdog) {
                return (processing, watchdog)
            }
        }
        return nil
    }

    func handleLaunch() {
        // A run that started in a previous process has an unknown outcome.
        // Treat it as uncertain and require a manual confirmation before more
        // unattended refreshes.
        if defaults.string(forKey: Keys.activeRunID) != nil {
            defaults.removeObject(forKey: Keys.activeRunID)
            defaults.set(true, forKey: Keys.needsConfirmation)
            defaults.set("A previous automatic refresh did not finish. Run a manual refresh before enabling automatic refreshes again.",
                         forKey: Keys.lastError)
        }
        guard enabled, !needsManualConfirmation else { return }
        registerAndSchedule()
    }

    func noteManualRefreshSucceeded() {
        guard needsManualConfirmation else { return }
        defaults.removeObject(forKey: Keys.needsConfirmation)
        defaults.removeObject(forKey: Keys.lastError)
        if enabled { registerAndSchedule() }
    }

    private func registerAndSchedule() {
        guard let ids = Self.resolveTaskIdentifiers() else {
            defaults.set("This build does not permit scheduled background refresh task identifiers.",
                         forKey: Keys.lastError)
            return
        }
        if !registered {
            registered = true
            BGTaskScheduler.shared.register(forTaskWithIdentifier: ids.processing, using: nil) { task in
                Task { @MainActor in
                    await self.run(task)
                }
            }
            BGTaskScheduler.shared.register(forTaskWithIdentifier: ids.watchdog, using: nil) { task in
                Task { @MainActor in
                    self.scheduleNext()
                    task.setTaskCompleted(success: true)
                }
            }
        }
        scheduleNext()
    }

    private func scheduleNext() {
        guard enabled, !needsManualConfirmation,
              let ids = Self.resolveTaskIdentifiers() else { return }
        let earliest = (lastRunAt ?? Date()).addingTimeInterval(TimeInterval(intervalHours * 3600))
        let request = BGProcessingTaskRequest(identifier: ids.processing)
        request.earliestBeginDate = max(Date(), earliest)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        do {
            try BGTaskScheduler.shared.submit(request)
            defaults.removeObject(forKey: Keys.lastError)
        } catch {
            defaults.set("Could not schedule automatic refresh: \(error.localizedDescription)",
                         forKey: Keys.lastError)
        }
    }

    private func cancelScheduled() {
        guard let ids = Self.resolveTaskIdentifiers() else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: ids.processing)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: ids.watchdog)
    }

    private func run(_ task: BGTask) async {
        guard enabled, !needsManualConfirmation,
              !LCSelfSignerManager.shared.isBusy,
              LCSelfSignerManager.shared.activeAccount != nil else {
            scheduleNext()
            task.setTaskCompleted(success: true)
            return
        }
        let runID = UUID().uuidString
        defaults.set(runID, forKey: Keys.activeRunID)
        let completion = LCBackgroundTaskOnceCompletion(task)
        task.expirationHandler = { [defaults] in
            // Record the timeout here. If the process is killed before the
            // catch below runs, the next launch must not mistake a known
            // timeout for a crash with an unknown outcome.
            if defaults.string(forKey: Keys.activeRunID) == runID {
                defaults.removeObject(forKey: Keys.activeRunID)
                defaults.set("Automatic refresh was stopped because the system ended the background task.",
                             forKey: Keys.lastError)
                defaults.set(true, forKey: Keys.needsConfirmation)
            }
            completion.finish(success: false)
        }
        do {
            let summary = try await LCSelfSignerManager.shared.refreshSelf()
            guard !completion.isFinished else { return }
            defaults.removeObject(forKey: Keys.activeRunID)
            if let firstFailure = summary.failedItems.values.first {
                defaults.set(LCSelfSignerKeychain.scrubSensitiveTokens(firstFailure),
                             forKey: Keys.lastError)
                // A completed run that still failed an app is a real failure.
                // Stop until a manual refresh succeeds instead of retrying it
                // unattended on every interval.
                defaults.set(true, forKey: Keys.needsConfirmation)
                completion.finish(success: false)
                return
            }
            defaults.removeObject(forKey: Keys.lastError)
            defaults.set(Date(), forKey: Keys.lastRun)
            scheduleNext()
            completion.finish(success: true)
        } catch {
            guard !completion.isFinished else { return }
            defaults.removeObject(forKey: Keys.activeRunID)
            // A superseded or cancelled sign-in is not a failed refresh; don't
            // pause automatic refreshes or show "Sign-in was cancelled".
            let benign = (error is CancellationError)
                || { if case LCSelfSignerError.authenticationCancelled = error { return true }; return false }()
            if !benign {
                defaults.set(LCSelfSignerKeychain.scrubSensitiveTokens(error.localizedDescription),
                             forKey: Keys.lastError)
                // A thrown refresh is not transient from here: the next launch
                // would otherwise reschedule it forever. Require a manual refresh.
                defaults.set(true, forKey: Keys.needsConfirmation)
            }
            completion.finish(success: false)
        }
    }
}

/// Guards BGTask completion so expiration and normal finish cannot call
/// setTaskCompleted twice from different threads.
private final class LCBackgroundTaskOnceCompletion: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: false)
    private let task: BGTask

    init(_ task: BGTask) { self.task = task }

    var isFinished: Bool { lock.withLock { $0 } }

    func finish(success: Bool) {
        let first = lock.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        guard first else { return }
        task.setTaskCompleted(success: success)
    }
}
