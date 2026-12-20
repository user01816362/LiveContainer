//
//  LCBuiltInJITService.swift
//  LiveContainerSwiftUI
//
//  @MainActor @Observable standalone Built-In JIT coordinator supporting both
//  external sideloaded apps (via suspended launch + background audio/heartbeat
//  keep-alive + TXM brk #0xf00d handling) and child LiveProcess PIDs while
//  LiveContainer stays in the foreground.
//

import Darwin
import Foundation
import Observation
import os
#if canImport(UIKit)
import UIKit
#endif

@MainActor
@Observable
final class LCBuiltInJITService {
    static let shared = LCBuiltInJITService()

    struct ExternalInstalledApp: Identifiable, Hashable, Sendable {
        let id: String
        let bundleID: String
        let displayName: String
        let version: String
        let isSystemApp: Bool
    }

    enum SessionState: Equatable, Sendable {
        case idle
        case connecting(String)
        case attaching(String)
        case active(pid: Int, bundleID: String, appName: String, mode: String)
        case failed(String)
    }

    private(set) var state: SessionState = .idle
    private(set) var isBusy: Bool = false
    private(set) var installedExternalApps: [ExternalInstalledApp] = []
    private(set) var isLoadingApps: Bool = false
    private(set) var logs: [String] = []
    private(set) var lastError: String? = nil

    // MARK: - Private Runtime State

    @ObservationIgnored private let debugQueue = DispatchQueue(
        label: "com.kdt.livecontainer.builtin-jit.debug-loop",
        qos: .userInitiated
    )
    @ObservationIgnored private let heartbeatQueue = DispatchQueue(
        label: "com.kdt.livecontainer.builtin-jit.heartbeat",
        qos: .utility
    )
    @ObservationIgnored private let audioKeepAlive = LCSelfSignerAudioKeepAlive()
    @ObservationIgnored private var activeSession: LCBuiltInDebugProxySession?
    @ObservationIgnored private var activeStopToken: LCJITStopToken?
    @ObservationIgnored private var activeSessionID: UUID?
    @ObservationIgnored private var usesBackgroundKeepAlive = false
    #if canImport(UIKit)
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif

    private static let maxLogEntries = 400

    private init() {}

    // MARK: - Frozen Public API

    func refreshInstalledExternalApps() async {
        guard !isLoadingApps else { return }
        isLoadingApps = true
        lastError = nil
        defer { isLoadingApps = false }

        do {
            let (rpData, cachedPort) = try await prepareTransport(
                ensureDDI: false,
                statusPrefix: "Loading installed apps",
                updateSessionState: false
            )
            appendLog("Querying installed apps over RemotePairing tunnel…")
            let (entries, resolvedPort) = try await LCBuiltInJITBridge.listInstalledApps(
                rpPairingData: rpData,
                cachedPort: cachedPort
            )
            updateCachedPort(resolvedPort)

            let hostBundleID = (Bundle.main.bundleIdentifier ?? "").lowercased()
            let mapped = entries
                .filter { $0.bundleID.lowercased() != hostBundleID }
                .map { entry in
                    ExternalInstalledApp(
                        id: entry.bundleID,
                        bundleID: entry.bundleID,
                        displayName: entry.displayName,
                        version: entry.version,
                        isSystemApp: entry.isSystemApp
                    )
                }

            installedExternalApps = mapped
            appendLog("Found \(mapped.count) external app(s) on device.")
        } catch {
            let msg = formatError(error)
            lastError = msg
            appendLog("Failed to list installed apps: \(msg)")
        }
    }

    func launchExternalAppWithJIT(_ app: ExternalInstalledApp) async {
        await launchExternalAppWithJIT(bundleID: app.bundleID, displayName: app.displayName)
    }

    func launchExternalAppWithJIT(bundleID: String, displayName: String? = nil) async {
        let trimmedBundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = {
            if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return name
            }
            if let existing = installedExternalApps.first(where: { $0.bundleID.caseInsensitiveCompare(trimmedBundleID) == .orderedSame }) {
                return existing.displayName
            }
            return trimmedBundleID
        }()

        guard !trimmedBundleID.isEmpty else {
            failSession("Bundle identifier cannot be empty.")
            return
        }

        // CRITICAL HARD-BLOCK: Self-attach deadlocks XNU.
        if let selfBundleID = Bundle.main.bundleIdentifier,
           !selfBundleID.isEmpty,
           trimmedBundleID.caseInsensitiveCompare(selfBundleID) == .orderedSame {
            failSession(
                "Self-attach blocked: Built-In JIT cannot attach debugserver to LiveContainer's own bundle ID (\(selfBundleID)) because debugging your own process deadlocks XNU. Launch guest apps inside LiveContainer so they run in an isolated LiveProcess child PID."
            )
            return
        }

        await detach()

        isBusy = true
        lastError = nil
        state = .connecting("Preparing tunnel & DDI for \(resolvedName)…")
        appendLog("Starting Built-In JIT launch for \(resolvedName) (\(trimmedBundleID))…")

        let sessionID = UUID()
        activeSessionID = sessionID

        do {
            let (rpData, cachedPort) = try await prepareTransport(
                ensureDDI: true,
                statusPrefix: "Connecting to \(resolvedName)",
                updateSessionState: true
            )
            guard activeSessionID == sessionID else { return }

            state = .connecting("Opening debugserver & ProcessControl…")
            let debugSession = try await LCBuiltInJITBridge.openDebugSession(
                rpPairingData: rpData,
                cachedPort: cachedPort,
                includeProcessControl: true,
                includeHeartbeat: true
            )
            updateCachedPort(debugSession.resolvedPort)

            guard activeSessionID == sessionID else {
                debugSession.close()
                return
            }

            let stopToken = LCJITStopToken()
            activeSession = debugSession
            activeStopToken = stopToken

            // Start background keep-alive BEFORE suspending/switching to the external app.
            beginExternalBackgroundKeepAlive()

            state = .attaching("Launching \(resolvedName) suspended…")
            let pid: Int = try await withCheckedThrowingContinuation { continuation in
                debugQueue.async {
                    do {
                        let launchedPID = try debugSession.launchAppSuspended(
                            bundleID: trimmedBundleID,
                            killExisting: true
                        )
                        continuation.resume(returning: launchedPID)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }

            guard activeSessionID == sessionID else {
                debugSession.close()
                return
            }

            // Second hard-block check on the returned PID itself.
            if pid == Int(getpid()) {
                debugSession.close()
                stopExternalBackgroundKeepAlive()
                failSession(
                    "Self-attach blocked: target PID \(pid) matches LiveContainer's own process ID, which would deadlock XNU."
                )
                return
            }

            appendLog("Launched \(resolvedName) suspended (PID \(pid)).")

            let (mode, decodedJS) = LCBuiltInJITScriptEngine.resolveMode(customScript: nil)
            try await startServeLoop(
                sessionID: sessionID,
                debugSession: debugSession,
                stopToken: stopToken,
                pid: pid,
                bundleID: trimmedBundleID,
                appName: resolvedName,
                mode: mode,
                customJS: decodedJS,
                keepAliveInBackground: true
            )
        } catch {
            if activeSessionID == sessionID {
                teardownSession(sessionID: sessionID)
                failSession(formatError(error))
            }
        }
    }

    func attachToLiveProcess(pid: Int, bundleID: String, appName: String) async {
        await attachToLiveProcessWithScript(pid: pid, bundleID: bundleID, appName: appName, script: nil)
    }

    /// Internal entry point allowing `LCAppModel` / `LCDebugStudioManager` to pass a custom per-app JIT script.
    func attachToLiveProcessWithScript(
        pid: Int,
        bundleID: String,
        appName: String,
        script: String?
    ) async {
        let displayName = appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? bundleID : appName

        // CRITICAL HARD-BLOCK: Never attach to LiveContainer's own PID.
        guard pid > 0 else {
            failSession("Invalid LiveProcess PID (\(pid)).")
            return
        }
        let hostPID = Int(getpid())
        guard pid != hostPID else {
            failSession(
                "Self-attach blocked: PID \(pid) is LiveContainer's own PID. Attaching debugserver to the calling process deadlocks XNU; guest apps must run in a child LiveProcess PID."
            )
            return
        }

        await detach()

        isBusy = true
        lastError = nil
        state = .connecting("Preparing Built-In JIT for \(displayName) (PID \(pid))…")
        appendLog("Attaching Built-In JIT to child LiveProcess PID \(pid) (\(displayName))…")

        let sessionID = UUID()
        activeSessionID = sessionID

        do {
            let (rpData, cachedPort) = try await prepareTransport(
                ensureDDI: true,
                statusPrefix: "Connecting to \(displayName)",
                updateSessionState: true
            )
            guard activeSessionID == sessionID else { return }

            state = .attaching("Connecting debugserver to PID \(pid)…")
            let debugSession = try await LCBuiltInJITBridge.openDebugSession(
                rpPairingData: rpData,
                cachedPort: cachedPort,
                includeProcessControl: false,
                includeHeartbeat: true
            )
            updateCachedPort(debugSession.resolvedPort)

            guard activeSessionID == sessionID else {
                debugSession.close()
                return
            }

            let stopToken = LCJITStopToken()
            activeSession = debugSession
            activeStopToken = stopToken

            let (mode, decodedJS) = LCBuiltInJITScriptEngine.resolveMode(customScript: script)
            try await startServeLoop(
                sessionID: sessionID,
                debugSession: debugSession,
                stopToken: stopToken,
                pid: pid,
                bundleID: bundleID,
                appName: displayName,
                mode: mode,
                customJS: decodedJS,
                keepAliveInBackground: false
            )
        } catch {
            if activeSessionID == sessionID {
                teardownSession(sessionID: sessionID)
                failSession(formatError(error))
            }
        }
    }

    func detach() async {
        let prevSessionID = activeSessionID
        let prevSession = activeSession
        let prevToken = activeStopToken

        activeSessionID = nil
        activeSession = nil
        activeStopToken = nil
        prevToken?.stop()

        if let prevSession {
            appendLog("Detaching active Built-In JIT session…")
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    prevSession.sendDetachPacket()
                    prevSession.close()
                    continuation.resume()
                }
            }
        }

        stopExternalBackgroundKeepAlive()
        isBusy = false
        if prevSessionID != nil || state != .idle {
            state = .idle
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - Internal Serve Loop & Heartbeat

    private func startServeLoop(
        sessionID: UUID,
        debugSession: LCBuiltInDebugProxySession,
        stopToken: LCJITStopToken,
        pid: Int,
        bundleID: String,
        appName: String,
        mode: LCBuiltInJITMode,
        customJS: String?,
        keepAliveInBackground: Bool
    ) async throws {
        state = .attaching("Attaching to \(appName) (PID \(pid))…")

        // Start RSD heartbeat loop in background while the debug session stays attached.
        if mode.staysAttached && debugSession.hasHeartbeat {
            startHeartbeatLoop(sessionID: sessionID, debugSession: debugSession, stopToken: stopToken)
        }

        // Wait until `vAttach` completes (or fails), then return control to the caller while
        // the TXM breakpoint loop keeps serving in the background on `debugQueue`.
        try await withCheckedThrowingContinuation { (attachContinuation: CheckedContinuation<Void, Error>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)

            let completeAttach: @Sendable (Result<Void, Error>) -> Void = { result in
                let shouldResume = resumed.withLock { alreadyResumed -> Bool in
                    if alreadyResumed {
                        return false
                    }
                    alreadyResumed = true
                    return true
                }
                guard shouldResume else { return }
                attachContinuation.resume(with: result)
            }

            debugQueue.async { [weak self] in
                do {
                    let outcome = try LCBuiltInJITScriptEngine.attachAndServe(
                        pid: pid,
                        session: debugSession,
                        mode: mode,
                        customJS: customJS,
                        stopToken: stopToken,
                        onAttached: {
                            Task { @MainActor [weak self] in
                                guard let self, self.activeSessionID == sessionID else { return }
                                self.state = .active(
                                    pid: pid,
                                    bundleID: bundleID,
                                    appName: appName,
                                    mode: mode.rawValue
                                )
                                self.isBusy = false
                                self.appendLog("JIT active on \(appName) (PID \(pid), mode: \(mode.rawValue)).")
                            }
                            completeAttach(.success(()))
                        },
                        onPreparedRegion: { _ in },
                        log: { message in
                            Task { @MainActor [weak self] in
                                self?.appendLog(message)
                            }
                        }
                    )

                    // Ensure attach continuation always completes (e.g. immediate CS_DEBUGGED detach).
                    completeAttach(.success(()))

                    Task { @MainActor [weak self] in
                        guard let self, self.activeSessionID == sessionID else {
                            debugSession.close()
                            return
                        }
                        self.handleServeFinished(
                            sessionID: sessionID,
                            appName: appName,
                            pid: pid,
                            outcome: outcome,
                            keepAliveInBackground: keepAliveInBackground
                        )
                    }
                } catch {
                    completeAttach(.failure(error))
                    Task { @MainActor [weak self] in
                        guard let self, self.activeSessionID == sessionID else {
                            debugSession.close()
                            return
                        }
                        if stopToken.isStopped {
                            self.teardownSession(sessionID: sessionID)
                            self.state = .idle
                            self.isBusy = false
                        } else {
                            let msg = self.formatError(error)
                            self.teardownSession(sessionID: sessionID)
                            self.failSession(msg)
                        }
                    }
                }
            }
        }
    }

    private func handleServeFinished(
        sessionID: UUID,
        appName: String,
        pid: Int,
        outcome: LCBuiltInJITSessionOutcome,
        keepAliveInBackground: Bool
    ) {
        switch outcome {
        case .detached(let prepared):
            let suffix = prepared > 0
                ? " (\(ByteCountFormatter.string(fromByteCount: Int64(clamping: prepared), countStyle: .memory)) prepared)"
                : ""
            appendLog("Session detached for \(appName) (PID \(pid))\(suffix).")
        case .processExited(let code, _):
            appendLog("\(appName) (PID \(pid)) exited with status \(code).")
        case .processSignaled(let sig, _):
            appendLog("\(appName) (PID \(pid)) ended with signal \(sig).")
        case .cancelled:
            appendLog("JIT session cancelled for \(appName) (PID \(pid)).")
        }

        teardownSession(sessionID: sessionID)
        if keepAliveInBackground {
            stopExternalBackgroundKeepAlive()
        }
        isBusy = false
        state = .idle
    }

    private func startHeartbeatLoop(
        sessionID: UUID,
        debugSession: LCBuiltInDebugProxySession,
        stopToken: LCJITStopToken
    ) {
        heartbeatQueue.async { [weak self] in
            var interval: UInt64 = 15
            while !stopToken.isStopped && !debugSession.closed {
                do {
                    interval = try debugSession.heartbeatStep(intervalSeconds: interval)
                } catch {
                    if !stopToken.isStopped && !debugSession.closed {
                        Task { @MainActor [weak self] in
                            guard let self, self.activeSessionID == sessionID else { return }
                            self.appendLog("RSD heartbeat ended: \(error.localizedDescription)")
                        }
                    }
                    break
                }
            }
        }
    }

    // MARK: - Transport, DDI & Background Keep-Alive Helpers

    private func prepareTransport(
        ensureDDI: Bool,
        statusPrefix: String,
        updateSessionState: Bool
    ) async throws -> (rpPairingData: Data, cachedPort: UInt16?) {
        guard let rpData = LCSelfSignerKeychain.loadRPPairingData(), !rpData.isEmpty else {
            throw LCBuiltInJITError.missingPairingRecord
        }

        if updateSessionState {
            state = .connecting("\(statusPrefix): starting loopback…")
        }
        _ = LCSelfSignerWireGuardServer.shared.start()
        try await LCSelfSignerWireGuardServer.ensureLoopbackReady()

        var cachedPort = LCSelfSignerManager.shared.pairingStatus.cachedRPPairingPort

        if ensureDDI {
            if updateSessionState {
                state = .connecting("\(statusPrefix): verifying Developer Disk Image…")
            }
            do {
                let ddiResult = try await LCSelfSignerDeviceToolsService.shared.ensureAndMountDDI(
                    rpPairingData: rpData,
                    cachedPort: cachedPort,
                    progress: { [weak self] step in
                        Task { @MainActor [weak self] in
                            self?.appendLog("DDI: \(step)")
                        }
                    }
                )
                cachedPort = ddiResult.resolvedPort
                updateCachedPort(ddiResult.resolvedPort)
            } catch {
                // Log DDI warning but continue so already-mounted or non-Cryptex environments can still attach.
                appendLog("DDI check notice: \(formatError(error))")
            }
        }

        return (rpData, cachedPort)
    }

    private func updateCachedPort(_ port: UInt16) {
        guard port > 0 else { return }
        if LCSelfSignerManager.shared.pairingStatus.cachedRPPairingPort != port {
            LCSelfSignerManager.shared.pairingStatus.cachedRPPairingPort = port
        }
    }

    private func beginExternalBackgroundKeepAlive() {
        usesBackgroundKeepAlive = true
        audioKeepAlive.start()
        #if canImport(UIKit)
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "LCBuiltInJIT") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.backgroundTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
                    self.backgroundTaskID = .invalid
                }
            }
        }
        #endif
    }

    private func stopExternalBackgroundKeepAlive() {
        if usesBackgroundKeepAlive {
            usesBackgroundKeepAlive = false
            audioKeepAlive.stop()
        }
        #if canImport(UIKit)
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
        #endif
    }

    private func teardownSession(sessionID: UUID) {
        guard activeSessionID == sessionID else { return }
        activeSessionID = nil
        let token = activeStopToken
        let session = activeSession
        activeStopToken = nil
        activeSession = nil
        token?.stop()
        if let session {
            DispatchQueue.global(qos: .utility).async {
                session.close()
            }
        }
        stopExternalBackgroundKeepAlive()
    }

    private func failSession(_ message: String) {
        let scrubbed = LCSelfSignerKeychain.scrubSensitiveTokens(message)
        lastError = scrubbed
        state = .failed(scrubbed)
        isBusy = false
        appendLog("ERROR: \(scrubbed)")
    }

    private func formatError(_ error: Error) -> String {
        let raw = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return LCSelfSignerKeychain.scrubSensitiveTokens(raw)
    }

    private func appendLog(_ message: String) {
        let timestamp = Self.logTimeFormatter.string(from: Date())
        let line = "[\(timestamp)] \(LCSelfSignerKeychain.scrubSensitiveTokens(message))"
        logs.append(line)
        if logs.count > Self.maxLogEntries {
            logs.removeFirst(logs.count - Self.maxLogEntries)
        }
    }

    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
