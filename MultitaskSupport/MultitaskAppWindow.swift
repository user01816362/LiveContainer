//
//  MultitaskAppWindow.swift
//  LiveContainer
//
//  Created by s s on 2025/5/17.
//
import SwiftUI

struct MultitaskAppInfo: Sendable {
    var displayName: String
    var dataUUID: String
    var bundleId: String
    
    init(displayName: String, dataUUID: String, bundleId: String) {
        self.displayName = displayName
        self.dataUUID = dataUUID
        self.bundleId = bundleId
    }
}

@MainActor @objc class MultitaskWindowManager: NSObject {
    static var openWindowAction: OpenWindowAction?
    static var appDict: [String: MultitaskAppInfo] = [:]
    
    @objc class func openAppWindow(displayName: String, dataUUID: String, bundleId: String, pidCallback: (@Sendable (NSNumber, Error?) -> Void)?) {
        DataManager.shared.model.enableMultipleWindow = true
        guard !dataUUID.isEmpty, !bundleId.isEmpty else {
            let error = NSError(
                domain: "LiveProcess",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing bundle identifier or container identifier."]
            )
            pidCallback?(NSNumber(value: 0), error)
            return
        }
        guard let openWindowAction else {
            let error = NSError(
                domain: "LiveProcess",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Window opener is not available."]
            )
            pidCallback?(NSNumber(value: 0), error)
            return
        }
        if let pidCallback {
            DataManager.shared.model.registerPidCallback(for: dataUUID, callback: pidCallback)
        } else {
            DataManager.shared.model.cancelPidCallback(for: dataUUID)
        }
        appDict[dataUUID] = MultitaskAppInfo(displayName: displayName, dataUUID: dataUUID, bundleId: bundleId)
        openWindowAction(id: "appView", value: dataUUID)
    }
    
    @objc class func openExistingAppWindow(dataUUID: String) -> Bool {
        for a in appDict {
            if a.value.dataUUID == dataUUID {
                openWindowAction?(id: "appView", value: a.key)
                return true
            }
        }
        return false
    }
}

struct AppSceneViewSwiftUI: UIViewControllerRepresentable {
    @Binding var show: Bool
    let bundleId: String
    let dataUUID: String
    let initSize: CGSize
    let onAppInitialize: @MainActor (Int32, Error?) -> Void
    
    @MainActor
    class Coordinator: NSObject, AppSceneViewControllerDelegate {
        let onExit: @MainActor () -> Void
        let onAppInitialize: @MainActor (Int32, Error?) -> Void
        init(onAppInitialize: @escaping @MainActor (Int32, Error?) -> Void, onExit: @escaping @MainActor () -> Void) {
            self.onAppInitialize = onAppInitialize
            self.onExit = onExit
        }
        
        func appSceneVCAppDidExit(_: AppSceneViewController) {
            onExit()
        }
        
        func appSceneVC(_ vc: AppSceneViewController, didInitializeWithError error: (any Error)?) {
            (vc.view.window?.windowScene?.statusBarManager as? LCStatusBarManager)?.nativeWindowViewController = vc
            onAppInitialize(vc.pid, error)
        }
        
        func appSceneVCWillActivateScene(_ vc: AppSceneViewController) {
            vc.updateSettings { settings in
                guard let settings else { return }
                let defaultInsets = vc.view.window?.safeAreaInsets ?? .zero
                settings.peripheryInsets = defaultInsets
                settings.safeAreaInsetsPortrait = defaultInsets
                settings.deviceOrientation = UIDevice.current.orientation
                let orientation = vc.view.window?.windowScene?.effectiveGeometry.interfaceOrientation ?? .portrait
                settings.setInterfaceOrientation(orientation)
                if(settings.interfaceOrientation().isLandscape) {
                    settings.setFrame(CGRect(x: 0, y: 0, width: vc.view.frame.size.height, height: vc.view.frame.size.width))
                } else {
                    settings.setFrame(CGRect(x: 0, y: 0, width: vc.view.frame.size.width, height: vc.view.frame.size.height))
                }
            }
            // fix live resize
            if !vc.emulatedViewportEnabled {
                vc.contentView?.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            }
        }
        
        func appSceneVC(_ vc: AppSceneViewController, didUpdateFrom settings: UIMutableApplicationSceneSettings, transitionContext context: Any?, lifecycleActionType actionType: UInt32) {
            guard let scene = vc.presenter?.scene else { return }
            settings.interruptionPolicy = 0
            if vc.emulatedViewportEnabled && vc.hasSpoofedViewport {
                let vp = vc.emulatedViewportSize
                let portraitW = min(vp.width, vp.height)
                let portraitH = max(vp.width, vp.height)
                settings.setFrame(CGRect(x: 0, y: 0, width: portraitW, height: portraitH))
                vc.applyViewportLayout(forAvailableSize: vc.view.bounds.size, interfaceOrientation: settings.interfaceOrientation())
            }
            //settings.peripheryInsets = vc.view.window?.safeAreaInsets ?? .zero
            scene.updateSettings(settings, withTransitionContext: context, completion: nil)
            // Not sure what actionType 2 is, but it's only set when this scene enters foreground, so we can pass URL scheme here
            if actionType == 2, let launchUrl = UserDefaults.standard.string(forKey: "launchAppUrlScheme") {
                UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
                vc.openURLScheme(launchUrl)
            }
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(onAppInitialize: onAppInitialize, onExit: {
            show = false
        })
    }
    
    func makeUIViewController(context: Context) -> UIViewController {
        guard let vc = AppSceneViewController(bundleId: bundleId, dataUUID: dataUUID, delegate: context.coordinator) else {
            let error = NSError(
                domain: "LiveProcess",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to initialize AppSceneViewController."]
            )
            onAppInitialize(0, error)
            return UIViewController()
        }
        return vc
    }
    
    func updateUIViewController(_ vc: UIViewController, context _: Context) {
        if let vc = vc as? AppSceneViewController {
            if !show {
                vc.terminate()
            }
        }
    }

    static func dismantleUIViewController(_ vc: UIViewController, coordinator _: Coordinator) {
        if let vc = vc as? AppSceneViewController {
            vc.terminate()
            if let uuid = vc.dataUUID {
                MultitaskWindowManager.appDict.removeValue(forKey: uuid)
                let error = NSError(
                    domain: "LiveProcess",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Multitask app window was dismantled before initialization completed."]
                )
                DataManager.shared.model.resolvePidCallback(for: uuid, pid: 0, error: error)
            }
        }
    }
}

struct MultitaskAppWindow: View {
    private let windowId: String
    @State var show = true
    @State var pid = 0
    @State var appInfo: MultitaskAppInfo?
    @State var errorMessage: String? = nil
    @State private var launchGeneration: UInt64 = 0
    @State private var hasScheduledAutoClose = false
    @State private var didRequestManualClose = false
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @Environment(\.openWindow) var openWindow
    @AppStorage("LCSkipTerminatedScreen", store: LCUtils.appGroupUserDefault) var skipTerminatedScreen = false
    @AppStorage("LCRestartTerminatedApp", store: LCUtils.appGroupUserDefault) var restartTerminatedApp = false
    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
    init(id: String) {
        self.windowId = id
        _appInfo = State(initialValue: MultitaskWindowManager.appDict[id])
    }
    
    var body: some View {
        Group {
            if show, let appInfo {
                GeometryReader { geometry in
                    AppSceneViewSwiftUI(
                        show: $show,
                        bundleId: appInfo.bundleId,
                        dataUUID: appInfo.dataUUID,
                        initSize: geometry.size,
                        onAppInitialize: { pid, error in
                            DataManager.shared.model.resolvePidCallback(for: appInfo.dataUUID, pid: pid, error: error)
                            let errorDescription = error?.localizedDescription
                            Task { @MainActor in
                                if let errorDescription {
                                    if self.errorMessage == nil {
                                        self.errorMessage = errorDescription
                                    }
                                } else {
                                    self.pid = Int(pid)
                                }
                            }
                        }
                    )
                    .id(launchGeneration)
                    .background { Color.black }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .ignoresSafeArea(.all, edges: .all)
                .navigationTitle(Text("\(appInfo.displayName) - \(String(pid))"))
                .onReceive(pub) { out in
                    if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                        didRequestManualClose = true
                        show = false
                    }
                }
                .onDisappear {
                    resolvePendingLaunchIfNeeded(reason: "Multitask app window closed before initialization completed.")
                }
                
            } else if skipTerminatedScreen, let appInfo {
                Color.clear
                    .ignoresSafeArea(.all, edges: .all)
                    .onAppear {
                        guard !didRequestManualClose else { return }
                        if restartTerminatedApp {
                            MultitaskRelaunchManager.scheduleRelaunchIfNeeded(bundleId: appInfo.bundleId, dataUUID: appInfo.dataUUID, isManualTermination: false)
                        }
                        if !hasScheduledAutoClose {
                            hasScheduledAutoClose = true
                            Task { @MainActor in
                                requestSceneDestruction(isManual: false)
                            }
                        }
                    }
            } else {
                VStack(spacing: 12) {
                    Text("lc.multitaskAppWindow.appTerminated".loc)
                        .font(.largeTitle)
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(.body, design: .monospaced))
                        Button("lc.common.copy".loc) {
                            UIPasteboard.general.string = errorMessage
                            requestSceneDestruction(isManual: true)
                        }
                        .buttonStyle(.bordered)
                    }
                    HStack(spacing: 12) {
                        if let appInfo {
                            Button("Relaunch") {
                                relaunchInWindow(appInfo: appInfo)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        Button("lc.common.close".loc) {
                            requestSceneDestruction(isManual: true)
                        }
                        .buttonStyle(.bordered)
                    }
                }.onAppear {
                    // appInfo == nil indicates this is the first scene opened in this launch. We don't want this so we open lc's main scene and close this view
                    // however lc's main view may already be starting in another scene so we wait a bit before opening the main view
                    // also we have to keep the view open for a little bit otherwise lc will be killed by iOS
                    if appInfo == nil {
                        resolvePendingLaunchIfNeeded(reason: "Multitask app window info was unavailable.")
                        if DataManager.shared.model.mainWindowOpened {
                            requestSceneDestruction()
                        } else {
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(300))
                                if !DataManager.shared.model.mainWindowOpened {
                                    openWindow(id: "Main")
                                }
                                try? await Task.sleep(for: .milliseconds(300))
                                requestSceneDestruction()
                            }
                        }
                    }
                }
            }
        }
        .onDisappear {
            resolvePendingLaunchIfNeeded(reason: "Multitask app window closed before initialization completed.")
        }
    }

    private func resolvePendingLaunchIfNeeded(reason: String) {
        let key = appInfo?.dataUUID ?? windowId
        let error = NSError(
            domain: "LiveProcess",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: reason]
        )
        DataManager.shared.model.resolvePidCallback(for: key, pid: 0, error: error)
    }
    
    private func relaunchInWindow(appInfo: MultitaskAppInfo) {
        if let appModel = MultitaskRelaunchManager.lookupAppModel(bundleId: appInfo.bundleId),
           appModel.appInfo.isJITNeeded || appModel.appInfo.is32bit {
            requestSceneDestruction(isManual: true)
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))
                try? await appModel.runApp(multitask: true, containerFolderName: appInfo.dataUUID)
            }
            return
        }
        errorMessage = nil
        pid = 0
        hasScheduledAutoClose = false
        didRequestManualClose = false
        MultitaskWindowManager.appDict[appInfo.dataUUID] = appInfo
        launchGeneration &+= 1
        show = true
    }

    private func requestSceneDestruction(isManual: Bool = false) {
        if isManual {
            didRequestManualClose = true
        }
        guard let session = sceneDelegate.window?.windowScene?.session else { return }
        UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { error in
            print(error)
        }
    }
}

import os

@objcMembers
final class MultitaskRelaunchManager: NSObject {
    private static let pendingKeysLock = OSAllocatedUnfairLock(initialState: Set<String>())
    
    static func scheduleRelaunchIfNeeded(bundleId: String, dataUUID: String, isManualTermination: Bool) {
        let defaults = LCUtils.appGroupUserDefault
        let multitaskMode = MultitaskMode(rawValue: defaults.integer(forKey: "LCMultitaskMode")) ?? .virtualWindow
        guard defaults.bool(forKey: "LCSkipTerminatedScreen"),
              defaults.bool(forKey: "LCRestartTerminatedApp"),
              multitaskMode == .virtualWindow || multitaskMode == .nativeWindow,
              !isManualTermination else { return }
        
        let key = "\(bundleId)#\(dataUUID)"
        guard markPendingIfNeeded(key: key) else { return }
        
        Task {
            defer { clearPending(key: key) }
            try? await Task.sleep(nanoseconds: 500_000_000)
            await relaunchApp(bundleId: bundleId, dataUUID: dataUUID)
        }
    }
    
    private static func markPendingIfNeeded(key: String) -> Bool {
        pendingKeysLock.withLock { $0.insert(key).inserted }
    }
    
    private static func clearPending(key: String) {
        pendingKeysLock.withLock {
            _ = $0.remove(key)
        }
    }
    
    @MainActor
    private static func relaunchApp(bundleId: String, dataUUID: String) async {
        guard let appModel = lookupAppModel(bundleId: bundleId),
              (appModel.appInfo.lastLaunched?.distance(to: .now) ?? .infinity) > 2
        else {
            return
        }
        
        do {
            try await appModel.runApp(multitask: true, containerFolderName: dataUUID)
        } catch {
            print("Failed to restart \(bundleId): \(error)")
        }
    }
    
    @MainActor static func lookupAppModel(bundleId: String) -> LCAppModel? {
        let sharedModel = DataManager.shared.model
        if let app = sharedModel.apps.first(where: { $0.appInfo.relativeBundlePath == bundleId }) {
            return app
        }
        return sharedModel.hiddenApps.first(where: { $0.appInfo.relativeBundlePath == bundleId })
    }
}
