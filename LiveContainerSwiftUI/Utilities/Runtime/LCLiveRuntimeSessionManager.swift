//
//  LCLiveRuntimeSessionManager.swift
//  LiveContainerSwiftUI
//
//  Unified smart runtime launch coordinator & single shared LCDebugStudioManager
//  lifecycle owner across Multitask Stage Mode (100% fullscreen + collapsed dock
//  + headless LCDebugAgent), Multitask Windowed, Framed Debug Studio, and
//  Standalone launches.
//

import Foundation
import Observation
import UIKit
import os

// MARK: - Shared Launch Contracts

enum LCLiveLaunchMode: String, Sendable {
    case auto, stage, multitask
    case debugStudio = "debug_studio"
    case standalone
}

struct LCLiveLaunchResult: Sendable {
    let ok: Bool
    let modeUsed: String
    let pid: Int32?
    let message: String
    let requiresStandaloneConfirmation: Bool
}

// MARK: - Objective-C Lifecycle Bridge

@MainActor
@objc(LCLiveRuntimeObjCBridge)
public final class LCLiveRuntimeObjCBridge: NSObject {
    @objc public class func handleGuestExited(dataUUID: String, pid: Int32) {
        LCLiveRuntimeSessionManager.shared.handleMultitaskGuestExited(dataUUID: dataUUID, pid: pid)
    }
}

// MARK: - Unified Runtime Session Manager

@MainActor
@Observable
final class LCLiveRuntimeSessionManager {
    static let shared = LCLiveRuntimeSessionManager()

    private(set) var activeMode: LCLiveLaunchMode? = nil
    private(set) var activeApp: LCAppModel? = nil
    private(set) var activeAppName: String? = nil
    private(set) var activeBundleID: String? = nil
    private(set) var activeDataUUID: String? = nil
    private(set) var activePID: Int32? = nil

    /// Data container UUIDs that were launched in Multitask with `LCDebugAgent` enabled.
    private(set) var debugEnabledDataUUIDs: Set<String> = []

    /// Single strongly-owned debug manager when running headless debug sessions
    /// (Stage / Multitask). Framed Debug Studio registers its own instance here
    /// via `registerDebugStudioSession` so all agent tools share one source of truth.
    private(set) var managedDebugManager: LCDebugStudioManager? = nil

    private init() {}

    func markDebugEnabled(forDataUUID dataUUID: String) {
        guard !dataUUID.isEmpty else { return }
        debugEnabledDataUUIDs.insert(dataUUID)
    }

    func clearDebugEnabled(forDataUUID dataUUID: String) {
        guard !dataUUID.isEmpty else { return }
        debugEnabledDataUUIDs.remove(dataUUID)
    }

    func isDebugEnabled(forDataUUID dataUUID: String) -> Bool {
        guard !dataUUID.isEmpty else { return false }
        return debugEnabledDataUUIDs.contains(dataUUID)
    }

    // MARK: - Headless Multitask / Stage Debug Attachment

    @discardableResult
    func startManagedDebugSession(
        app: LCAppModel,
        dataUUID: String,
        pid: Int32,
        mode: LCLiveLaunchMode
    ) -> LCDebugStudioManager {
        if let existing = managedDebugManager {
            existing.disconnect(clearPersistedSession: false)
        }

        let manager = LCDebugStudioManager()
        managedDebugManager = manager
        activeMode = mode
        activeApp = app
        activeAppName = app.displayName
        activeBundleID = app.bundleIdentifier
        activeDataUUID = dataUUID
        activePID = pid > 0 ? pid : nil
        markDebugEnabled(forDataUUID: dataUUID)

        DataManager.shared.model.activeDebugManager = manager
        manager.startConnecting(expectedPID: pid)

        #if !targetEnvironment(simulator)
        if app.appInfo.isJITNeeded && pid > 0 {
            Task {
                await manager.attachJIT(for: app)
            }
        }
        #endif

        return manager
    }

    func attachDebugSessionIfNeeded(
        app: LCAppModel,
        dataUUID: String,
        pid: Int32,
        mode: LCLiveLaunchMode
    ) {
        if let current = DataManager.shared.model.activeDebugManager,
           activeDataUUID == dataUUID,
           (pid <= 0 || current.telemetryStore.pid == Int(pid)) {
            activeMode = mode
            activeApp = app
            activeAppName = app.displayName
            activeBundleID = app.bundleIdentifier
            if !current.isConnected && !current.isConnecting && pid > 0 {
                current.startConnecting(expectedPID: pid)
            }
            return
        }

        if pid > 0 {
            _ = startManagedDebugSession(app: app, dataUUID: dataUUID, pid: pid, mode: mode)
        } else {
            activeMode = mode
            activeApp = app
            activeAppName = app.displayName
            activeBundleID = app.bundleIdentifier
            activeDataUUID = dataUUID
        }
    }

    func recordNonDebugMultitaskSession(
        app: LCAppModel,
        dataUUID: String,
        pid: Int32?,
        mode: LCLiveLaunchMode
    ) {
        activeMode = mode
        activeApp = app
        activeAppName = app.displayName
        activeBundleID = app.bundleIdentifier
        activeDataUUID = dataUUID
        activePID = pid
    }

    // MARK: - Framed Debug Studio Registration (Zero Duplication)

    func registerDebugStudioSession(app: LCAppModel, manager: LCDebugStudioManager) {
        if let previousManaged = managedDebugManager, previousManaged !== manager {
            previousManaged.disconnect(clearPersistedSession: false)
            managedDebugManager = nil
        }

        activeMode = .debugStudio
        activeApp = app
        activeAppName = app.displayName
        activeBundleID = app.bundleIdentifier
        activeDataUUID = app.uiSelectedContainer?.folderName ?? app.uiDefaultDataFolder
        activePID = manager.telemetryStore.pid > 0 ? Int32(manager.telemetryStore.pid) : nil

        DataManager.shared.model.activeDebugManager = manager
    }

    func updateDebugStudioPID(_ pid: Int32, for manager: LCDebugStudioManager) {
        guard DataManager.shared.model.activeDebugManager === manager else { return }
        activePID = pid > 0 ? pid : nil
        if LCAgentOverlayManager.shared.isPresented {
            LCAgentOverlayManager.shared.updateSessionContext(
                appName: activeAppName,
                bundleID: activeBundleID,
                pid: activePID
            )
        }
    }

    func unregisterDebugStudioSession(manager: LCDebugStudioManager) {
        if DataManager.shared.model.activeDebugManager === manager {
            DataManager.shared.model.activeDebugManager = nil
        }
        if activeMode == .debugStudio {
            activeMode = nil
            activeApp = nil
            activeAppName = nil
            activeBundleID = nil
            activeDataUUID = nil
            activePID = nil
        }
        if MultitaskDockManager.shared.apps.isEmpty && DataManager.shared.model.activeDebugApp == nil {
            LCAgentOverlayManager.shared.handleGuestSessionEnded()
        }
    }

    // MARK: - Guest Exit Cleanup

    func handleMultitaskGuestExited(dataUUID: String, pid: Int32) {
        if !dataUUID.isEmpty {
            debugEnabledDataUUIDs.remove(dataUUID)
        }
        let matchesActiveUUID = !dataUUID.isEmpty && activeDataUUID == dataUUID
        let matchesActivePID = pid > 0 && activePID == pid

        if matchesActiveUUID || matchesActivePID {
            if let activeUUID = activeDataUUID, !activeUUID.isEmpty {
                debugEnabledDataUUIDs.remove(activeUUID)
            }
            if let managed = managedDebugManager {
                managed.markGuestExited(pid: pid > 0 ? pid : activePID)
                if DataManager.shared.model.activeDebugManager === managed {
                    DataManager.shared.model.activeDebugManager = nil
                }
                managedDebugManager = nil
            }
            activeMode = nil
            activeApp = nil
            activeAppName = nil
            activeBundleID = nil
            activeDataUUID = nil
            activePID = nil
        }

        // Hide floating overlay automatically when no guest app remains active (unless user pinned floating mode).
        let remainingOtherApps = MultitaskDockManager.shared.apps.filter { $0.appUUID != dataUUID }
        if remainingOtherApps.isEmpty && DataManager.shared.model.activeDebugApp == nil {
            LCAgentOverlayManager.shared.handleGuestSessionEnded()
        }
    }

    func disconnectManagedDebugSession(clearPersistedSession: Bool = true) {
        if let managed = managedDebugManager {
            managed.disconnect(clearPersistedSession: clearPersistedSession)
            if DataManager.shared.model.activeDebugManager === managed {
                DataManager.shared.model.activeDebugManager = nil
            }
            managedDebugManager = nil
        }
    }
}

// MARK: - Smart Runtime Launcher

@MainActor
enum LCLiveRuntimeLauncher {
    static func launch(
        app: LCAppModel,
        mode: LCLiveLaunchMode = .auto,
        attachDebug: Bool = true,
        allowStandaloneRestart: Bool = false,
        showFloatingAgentOverlay: Bool = true
    ) async -> LCLiveLaunchResult {
        // 1. Authenticate locked/hidden apps before launching in any mode.
        if (app.uiIsLocked || app.uiIsHidden) && !DataManager.shared.model.isHiddenAppUnlocked {
            do {
                let authenticated = try await LCUtils.authenticateUser()
                guard authenticated else {
                    return LCLiveLaunchResult(
                        ok: false,
                        modeUsed: mode.rawValue,
                        pid: nil,
                        message: "Authentication was cancelled for locked app '\(app.displayName)'.",
                        requiresStandaloneConfirmation: false
                    )
                }
            } catch {
                return LCLiveLaunchResult(
                    ok: false,
                    modeUsed: mode.rawValue,
                    pid: nil,
                    message: "Authentication failed for '\(app.displayName)': \(error.localizedDescription)",
                    requiresStandaloneConfirmation: false
                )
            }
        }

        // 2. Ensure the app has a valid container and relative bundle path.
        ensureDefaultContainerIfNeeded(for: app)

        guard let relativeBundlePath = app.appInfo.relativeBundlePath,
              !relativeBundlePath.isEmpty,
              let dataUUID = app.uiSelectedContainer?.folderName ?? app.uiDefaultDataFolder,
              !dataUUID.isEmpty else {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: mode.rawValue,
                pid: nil,
                message: "Unable to resolve bundle path or data container for '\(app.displayName)'.",
                requiresStandaloneConfirmation: false
            )
        }

        // 3. Resolve `.auto` into `.stage` vs `.standalone` (with confirmation guard).
        let effectiveMode: LCLiveLaunchMode
        switch mode {
        case .auto:
            if let blocker = multitaskBlockerReason(for: app) {
                guard allowStandaloneRestart else {
                    return LCLiveLaunchResult(
                        ok: false,
                        modeUsed: LCLiveLaunchMode.standalone.rawValue,
                        pid: nil,
                        message: "\(blocker) Launching standalone restarts LiveContainer (SIGKILL) and interrupts the active Agent session. Confirm with the user before retrying with allowStandaloneRestart = true.",
                        requiresStandaloneConfirmation: true
                    )
                }
                effectiveMode = .standalone
            } else {
                effectiveMode = .stage
            }
        case .stage, .multitask, .debugStudio, .standalone:
            effectiveMode = mode
        }

        // 4. Dispatch to concrete launch path.
        switch effectiveMode {
        case .stage, .multitask:
            return await launchInMultitask(
                app: app,
                relativeBundlePath: relativeBundlePath,
                dataUUID: dataUUID,
                mode: effectiveMode,
                attachDebug: attachDebug,
                allowStandaloneRestart: allowStandaloneRestart,
                showFloatingAgentOverlay: showFloatingAgentOverlay
            )
        case .debugStudio:
            return await launchInDebugStudio(
                app: app,
                dataUUID: dataUUID,
                showFloatingAgentOverlay: showFloatingAgentOverlay
            )
        case .standalone:
            return await launchStandalone(
                app: app,
                attachDebug: attachDebug,
                allowStandaloneRestart: allowStandaloneRestart
            )
        case .auto:
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: LCLiveLaunchMode.auto.rawValue,
                pid: nil,
                message: "Unexpected unresolved launch mode.",
                requiresStandaloneConfirmation: false
            )
        }
    }

    // MARK: - Multitask Stage & Windowed Path

    private static func launchInMultitask(
        app: LCAppModel,
        relativeBundlePath: String,
        dataUUID: String,
        mode: LCLiveLaunchMode,
        attachDebug: Bool,
        allowStandaloneRestart: Bool,
        showFloatingAgentOverlay: Bool
    ) async -> LCLiveLaunchResult {
        if let hardBlocker = hardMultitaskBlockerReason(for: app) {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: mode.rawValue,
                pid: nil,
                message: hardBlocker,
                requiresStandaloneConfirmation: !allowStandaloneRestart
            )
        }

        if let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: dataUUID) {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: mode.rawValue,
                pid: nil,
                message: "'\(app.displayName)' is already running in \(runningLC). Close it there first.",
                requiresStandaloneConfirmation: false
            )
        }

        let sharedModel = DataManager.shared.model

        // If already running in Multitask, focus it and apply Stage maximized/collapsed dock if requested.
        if MultitaskManager.isUsing(container: dataUUID) {
            if sharedModel.isStudioPresented {
                sharedModel.isStudioPresented = false
                try? await Task.sleep(for: .milliseconds(300))
            }

            let existingDecoratedVC = findDecoratedViewController(forDataUUID: dataUUID)
            _ = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: dataUUID)
            if existingDecoratedVC == nil {
                _ = MultitaskWindowManager.openExistingAppWindow(dataUUID: dataUUID)
            }

            if mode == .stage {
                if let vc = existingDecoratedVC, !vc.isMaximized {
                    vc.maximizeWindow()
                }
                let dock = MultitaskDockManager.shared
                if !dock.isCollapsed {
                    dock.toggleDockCollapse()
                } else {
                    dock.notifyDockCollapseChanged()
                }
            }

            let existingPID: Int32? = {
                guard let pid = existingDecoratedVC?.appSceneVC?.pid, pid > 0 else { return nil }
                return pid
            }()

            let modeLabel = mode == .stage ? "Stage (full-screen Multitask)" : "Multitask"
            let sessionManager = LCLiveRuntimeSessionManager.shared
            let isActiveDebugConnectedForContainer = sharedModel.activeDebugManager?.isConnected == true
                && (sessionManager.activeDataUUID == nil || sessionManager.activeDataUUID == dataUUID)
            let hasDebugAgent = sessionManager.isDebugEnabled(forDataUUID: dataUUID) || isActiveDebugConnectedForContainer

            if attachDebug && !hasDebugAgent {
                sessionManager.recordNonDebugMultitaskSession(
                    app: app,
                    dataUUID: dataUUID,
                    pid: existingPID,
                    mode: mode
                )
                if showFloatingAgentOverlay {
                    LCAgentOverlayManager.shared.showOverlay(
                        forAppName: app.displayName,
                        bundleID: app.bundleIdentifier,
                        pid: existingPID
                    )
                }
                return LCLiveLaunchResult(
                    ok: false,
                    modeUsed: mode.rawValue,
                    pid: existingPID,
                    message: "'\(app.displayName)' is already running in \(modeLabel) mode without LCDebugAgent attached. Close the running app and relaunch with debug enabled, or retry with attachDebug=false.",
                    requiresStandaloneConfirmation: false
                )
            }

            var debugNote = ""
            if attachDebug {
                sessionManager.attachDebugSessionIfNeeded(
                    app: app,
                    dataUUID: dataUUID,
                    pid: existingPID ?? 0,
                    mode: mode
                )
                if let activeManager = sharedModel.activeDebugManager {
                    let connected = activeManager.isConnected
                        ? true
                        : await waitForDebugConnection(manager: activeManager, timeoutSeconds: 8.0)
                    debugNote = connected
                        ? " Debug Agent connected."
                        : " Debug Agent is connecting in the background."
                }
            } else {
                sessionManager.recordNonDebugMultitaskSession(
                    app: app,
                    dataUUID: dataUUID,
                    pid: existingPID,
                    mode: mode
                )
            }

            if showFloatingAgentOverlay {
                LCAgentOverlayManager.shared.showOverlay(
                    forAppName: app.displayName,
                    bundleID: app.bundleIdentifier,
                    pid: existingPID
                )
            }

            return LCLiveLaunchResult(
                ok: true,
                modeUsed: mode.rawValue,
                pid: existingPID,
                message: "Brought running '\(app.displayName)' to front in \(modeLabel) mode.\(debugNote)",
                requiresStandaloneConfirmation: false
            )
        }

        if app.isAppRunning || app.isSigningInProgress {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: mode.rawValue,
                pid: nil,
                message: "'\(app.displayName)' is already launching or signing. Wait until it finishes and try again.",
                requiresStandaloneConfirmation: false
            )
        }

        // If Framed Debug Studio is currently open for any app, dismiss it cleanly first.
        if sharedModel.activeDebugApp != nil {
            sharedModel.activeDebugApp = nil
            try? await Task.sleep(for: .milliseconds(250))
        }

        app.isAppRunning = true
        defer {
            app.isAppRunning = false
        }

        do {
            try await app.signApp(force: false)
        } catch {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: mode.rawValue,
                pid: nil,
                message: "Signing failed for '\(app.displayName)': \(error.localizedDescription)",
                requiresStandaloneConfirmation: false
            )
        }

        if attachDebug {
            LCDebugStudioManager.clearStaleSessionMetadata()
        }

        // Dismiss full Studio Hub sheet so UISheetPresentationController finishes
        // dismissing before LCUtils.launchMultitaskGuestApp attaches the guest window & dock.
        if sharedModel.isStudioPresented {
            sharedModel.isStudioPresented = false
            try? await Task.sleep(for: .milliseconds(300))
        }

        let isStageMode = (mode == .stage)
        let pid: Int32
        do {
            pid = try await launchMultitaskProcess(
                relativeBundlePath: relativeBundlePath,
                displayName: app.displayName,
                dataUUID: dataUUID,
                debugMode: attachDebug,
                startMaximized: isStageMode,
                collapseDock: isStageMode
            )
        } catch {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: mode.rawValue,
                pid: nil,
                message: "Failed to launch '\(app.displayName)' in \(mode.rawValue) mode: \(error.localizedDescription)",
                requiresStandaloneConfirmation: false
            )
        }

        app.appInfo.lastLaunched = Date()

        var debugNote = ""
        if attachDebug {
            let manager = LCLiveRuntimeSessionManager.shared.startManagedDebugSession(
                app: app,
                dataUUID: dataUUID,
                pid: pid,
                mode: mode
            )
            let connected = await waitForDebugConnection(manager: manager, timeoutSeconds: 8.0)
            debugNote = connected
                ? " Debug Agent connected."
                : " Debug Agent is connecting in the background."
        } else {
            LCLiveRuntimeSessionManager.shared.clearDebugEnabled(forDataUUID: dataUUID)
            LCLiveRuntimeSessionManager.shared.recordNonDebugMultitaskSession(
                app: app,
                dataUUID: dataUUID,
                pid: pid > 0 ? pid : nil,
                mode: mode
            )
            #if !targetEnvironment(simulator)
            if app.appInfo.isJITNeeded && pid > 0 {
                let script = app.jitLaunchScriptJs
                await app.delegate?.jitLaunch(
                    withPID: Int(pid),
                    withScript: (script?.isEmpty == false) ? script : nil,
                    appName: app.displayName
                )
            }
            #endif
        }

        if showFloatingAgentOverlay {
            LCAgentOverlayManager.shared.showOverlay(
                forAppName: app.displayName,
                bundleID: app.bundleIdentifier,
                pid: pid > 0 ? pid : nil
            )
        }

        let modeDescription = isStageMode ? "Stage mode (full-screen Multitask)" : "Multitask windowed mode"
        return LCLiveLaunchResult(
            ok: true,
            modeUsed: mode.rawValue,
            pid: pid > 0 ? pid : nil,
            message: "Launched '\(app.displayName)' in \(modeDescription) (PID \(pid)).\(debugNote)",
            requiresStandaloneConfirmation: false
        )
    }

    // MARK: - Framed Debug Studio Path

    private static func launchInDebugStudio(
        app: LCAppModel,
        dataUUID: String,
        showFloatingAgentOverlay: Bool
    ) async -> LCLiveLaunchResult {
        guard LCUtils.liveProcessBundleIdentifier() != nil else {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: LCLiveLaunchMode.debugStudio.rawValue,
                pid: nil,
                message: "LiveProcess extension is required for Debug Studio. Reinstall LiveContainer with Keep Extensions enabled.",
                requiresStandaloneConfirmation: false
            )
        }

        if app.uiIs32bit {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: LCLiveLaunchMode.debugStudio.rawValue,
                pid: nil,
                message: "32-bit apps are not supported in Framed Debug Studio.",
                requiresStandaloneConfirmation: true
            )
        }

        if MultitaskManager.isUsing(container: dataUUID) {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: LCLiveLaunchMode.debugStudio.rawValue,
                pid: nil,
                message: "'\(app.displayName)' is already running in Multitask. Close it first to open Framed Debug Studio.",
                requiresStandaloneConfirmation: false
            )
        }

        let sharedModel = DataManager.shared.model
        sharedModel.isStudioPresented = false
        sharedModel.activeDebugApp = app

        var resolvedPID: Int32? = nil
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            if let manager = sharedModel.activeDebugManager, manager.isConnected {
                let p = Int32(manager.telemetryStore.pid)
                if p > 0 {
                    resolvedPID = p
                }
                break
            }
            try? await Task.sleep(for: .milliseconds(150))
        }

        if showFloatingAgentOverlay {
            LCAgentOverlayManager.shared.showOverlay(
                forAppName: app.displayName,
                bundleID: app.bundleIdentifier,
                pid: resolvedPID
            )
        }

        return LCLiveLaunchResult(
            ok: true,
            modeUsed: LCLiveLaunchMode.debugStudio.rawValue,
            pid: resolvedPID,
            message: "Opened '\(app.displayName)' in Framed Debug Studio.",
            requiresStandaloneConfirmation: false
        )
    }

    // MARK: - Standalone Path (Pre-SIGKILL Persistence Flush)

    private static func launchStandalone(
        app: LCAppModel,
        attachDebug: Bool,
        allowStandaloneRestart: Bool
    ) async -> LCLiveLaunchResult {
        guard allowStandaloneRestart else {
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: LCLiveLaunchMode.standalone.rawValue,
                pid: nil,
                message: "Standalone launch restarts LiveContainer (SIGKILL) and interrupts the active Agent session. Confirm with the user and retry with allowStandaloneRestart = true.",
                requiresStandaloneConfirmation: true
            )
        }

        if attachDebug {
            let sharedDefaults = UserDefaults.lcShared() ?? LCUtils.appGroupUserDefault
            sharedDefaults.set(app.bundleIdentifier, forKey: "LCDebugPendingBundleID")
            if let relPath = app.appInfo.relativeBundlePath, !relPath.isEmpty {
                sharedDefaults.set(relPath, forKey: "LCDebugPendingRelativePath")
            }
            sharedDefaults.synchronize()
        }

        // Flush Agent session thread & index synchronously to disk before SIGKILL.
        await flushAgentPersistenceBeforeExit()
        LCAgentOverlayManager.shared.hideOverlay()

        do {
            try await app.runApp(multitask: false)
            return LCLiveLaunchResult(
                ok: true,
                modeUsed: LCLiveLaunchMode.standalone.rawValue,
                pid: nil,
                message: "Launched '\(app.displayName)' in Standalone mode.",
                requiresStandaloneConfirmation: false
            )
        } catch {
            if attachDebug {
                let sharedDefaults = UserDefaults.lcShared() ?? LCUtils.appGroupUserDefault
                sharedDefaults.removeObject(forKey: "LCDebugPendingBundleID")
                sharedDefaults.removeObject(forKey: "LCDebugPendingRelativePath")
                sharedDefaults.synchronize()
            }
            return LCLiveLaunchResult(
                ok: false,
                modeUsed: LCLiveLaunchMode.standalone.rawValue,
                pid: nil,
                message: "Standalone launch failed for '\(app.displayName)': \(error.localizedDescription)",
                requiresStandaloneConfirmation: false
            )
        }
    }

    // MARK: - Internal Helpers

    private static func multitaskBlockerReason(for app: LCAppModel) -> String? {
        if let hard = hardMultitaskBlockerReason(for: app) {
            return hard
        }
        if app.uiIsMultitaskModeSpecificed == .no {
            return "'\(app.displayName)' has Multitask explicitly disabled in its per-app settings."
        }
        return nil
    }

    private static func hardMultitaskBlockerReason(for app: LCAppModel) -> String? {
        if app.uiIs32bit {
            return "'\(app.displayName)' is a 32-bit app and requires a standalone emulator launch."
        }
        if app.appInfo.defaultClassicMode != 0 {
            return "'\(app.displayName)' requires Classic Mode and cannot run in Multitask."
        }
        if LCUtils.liveProcessBundleIdentifier() == nil {
            return "LiveProcess extension is missing (reinstall LiveContainer with Keep Extensions enabled)."
        }
        return nil
    }

    private static func ensureDefaultContainerIfNeeded(for app: LCAppModel) {
        guard app.uiContainers.isEmpty else { return }
        let newName = NSUUID().uuidString
        let newContainer = LCContainer.makeNewContainer(folderName: newName, name: newName, isShared: app.uiIsShared)
        app.uiContainers.append(newContainer)
        if app.uiSelectedContainer == nil {
            app.uiSelectedContainer = newContainer
        }
        app.appInfo.containers = app.uiContainers
        newContainer.makeLCContainerInfoPlist(
            appIdentifier: app.bundleIdentifier,
            keychainGroupId: LCContainer.allocateKeychainGroupId(excluding: app.uiContainers)
        )
        app.appInfo.dataUUID = newName
        app.uiDefaultDataFolder = newName
    }

    private static func findDecoratedViewController(forDataUUID dataUUID: String) -> DecoratedAppSceneViewController? {
        guard let dockApp = MultitaskDockManager.shared.apps.first(where: { $0.appUUID == dataUUID }),
              let hostView = dockApp.view else {
            return nil
        }
        return hostView._viewDelegate() as? DecoratedAppSceneViewController
    }

    private static func launchMultitaskProcess(
        relativeBundlePath: String,
        displayName: String,
        dataUUID: String,
        debugMode: Bool,
        startMaximized: Bool,
        collapseDock: Bool
    ) async throws -> Int32 {
        try await withCheckedThrowingContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            LCUtils.launchMultitaskGuestApp(
                relativeBundlePath,
                displayName: displayName,
                dataUUID: dataUUID,
                debugMode: debugMode,
                startMaximized: startMaximized,
                collapseDock: collapseDock
            ) { pidNumber, error in
                let shouldResume = resumed.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                guard shouldResume else { return }
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let pidNumber, pidNumber.int32Value > 0 else {
                    continuation.resume(
                        throwing: NSError(
                            domain: "LiveProcess",
                            code: -4,
                            userInfo: [NSLocalizedDescriptionKey: "Failed to obtain PID from LiveProcess."]
                        )
                    )
                    return
                }
                continuation.resume(returning: pidNumber.int32Value)
            }
        }
    }

    private static func waitForDebugConnection(manager: LCDebugStudioManager, timeoutSeconds: TimeInterval) async -> Bool {
        if manager.isConnected {
            return true
        }
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if manager.isConnected {
                return true
            }
            if manager.connectionError != nil || !manager.isConnecting {
                return false
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return manager.isConnected
    }

    private static func flushAgentPersistenceBeforeExit() async {
        let agentManager = LCAgentSessionManager.shared
        let thread = agentManager.currentThread
        var summaries = agentManager.sessions

        if !thread.messages.isEmpty {
            let summary = thread.summary
            summaries.removeAll { $0.id == summary.id }
            summaries.insert(summary, at: 0)
            summaries.sort { $0.updatedAt > $1.updatedAt }

            let sessionsDir = LCPath.agentDataPath.appendingPathComponent("sessions", isDirectory: true)
            let threadURL = sessionsDir.appendingPathComponent("\(thread.id.uuidString).json")
            let indexURL = sessionsDir.appendingPathComponent("index.json")

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601

            let fm = FileManager.default
            try? fm.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
            if let threadData = try? encoder.encode(thread) {
                try? threadData.write(to: threadURL, options: .atomic)
            }
            if let indexData = try? encoder.encode(summaries) {
                try? indexData.write(to: indexURL, options: .atomic)
            }
        }

        // Allow any in-flight 250ms debounced persistence task to complete before SIGKILL.
        try? await Task.sleep(for: .milliseconds(300))
    }
}
