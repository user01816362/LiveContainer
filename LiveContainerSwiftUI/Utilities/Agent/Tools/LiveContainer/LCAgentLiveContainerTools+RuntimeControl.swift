//
//  LCAgentLiveContainerTools+RuntimeControl.swift
//  LiveContainerSwiftUI
//
//  Smart Launch, running app listing, and live multitask window control (`run_app`, `open_app_debug_studio`, `list_running_apps`, `control_running_app`).
//

import Foundation
import UIKit

extension LCAgentLiveContainerTools {
    // MARK: - 3. run_app & open_app_debug_studio (Smart Launch via LCLiveRuntimeLauncher)

    private static func positivePID(_ value: Int32?) -> Int? {
        guard let value, value > 0 else { return nil }
        return Int(value)
    }

    private static func positivePID(_ value: Int?) -> Int? {
        guard let value, value > 0 else { return nil }
        return value
    }

    private static func nonEmptyLaunchMessage(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    @MainActor
    static func executeRunApp(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        await executeSmartLaunch(
            args: args,
            defaultAttachDebug: false,
            defaultMode: .auto,
            toolLabel: "run_app",
            progressHandler: progressHandler
        )
    }

    @MainActor
    static func executeOpenAppDebugStudio(
        args: [String: LCJSONValue],
        progressHandler: (@MainActor @Sendable (String, String) -> Void)? = nil
    ) async -> LCAgentToolExecutionOutcome {
        await executeSmartLaunch(
            args: args,
            defaultAttachDebug: true,
            defaultMode: .auto,
            toolLabel: "open_app_debug_studio",
            progressHandler: progressHandler
        )
    }

    @MainActor
    private static func executeSmartLaunch(
        args: [String: LCJSONValue],
        defaultAttachDebug: Bool,
        defaultMode: LCLiveLaunchMode,
        toolLabel: String,
        progressHandler: (@MainActor @Sendable (String, String) -> Void)?
    ) async -> LCAgentToolExecutionOutcome {
        let bundleId = trimmedArg(args, "bundle_id")
        let name = trimmedArg(args, "name")
        guard !bundleId.isEmpty || !name.isEmpty else {
            return errorOutcome("Provide either 'bundle_id' or 'name' to launch an installed app.")
        }

        let attachDebug = args["attach_debug"]?.boolValue ?? defaultAttachDebug
        let allowStandaloneRestart = args["allow_standalone_restart"]?.boolValue ?? false
        let showFloatingOverlay = args["show_floating_overlay"]?.boolValue ?? true
        let modeRaw = (args["mode"]?.stringValue ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let launchMode: LCLiveLaunchMode
        switch modeRaw {
        case "", "auto", "default":
            launchMode = defaultMode
        case "stage":
            launchMode = .stage
        case "multitask":
            launchMode = .multitask
        case "debug_studio", "debugstudio":
            launchMode = .debugStudio
        case "standalone":
            launchMode = .standalone
        case "fullscreen":
            if attachDebug && !allowStandaloneRestart {
                launchMode = .stage
            } else {
                launchMode = .standalone
            }
        default:
            return errorOutcome(
                "Invalid mode '\(modeRaw)'. Allowed values: 'auto', 'stage', 'multitask', 'debug_studio', 'standalone', 'fullscreen', or 'default'."
            )
        }

        let containerArg = trimmedArg(args, "container_folder_name")
        let urlStr = trimmedArg(args, "url")
        let forceJIT = args["force_jit"]?.boolValue

        let model = DataManager.shared.model
        guard let app = LCAgentToolRegistry.findInstalledApp(in: model, bundleId: bundleId, name: name) else {
            return appNotFoundOutcome(model: model, bundleId: bundleId, name: name)
        }
        do {
            try await requireUnlockedIfNeeded(app)
        } catch {
            return errorOutcome(error.localizedDescription)
        }

        var resolvedContainerFolder: String? = nil
        if !containerArg.isEmpty {
            guard let matched = matchContainer(in: app.uiContainers, query: containerArg) else {
                let available = app.uiContainers.map { "\($0.name) [\($0.folderName)]" }.joined(separator: ", ")
                return errorOutcome("Container '\(containerArg)' not found on '\(app.displayName)'. Available: \(available.isEmpty ? "(none)" : available)")
            }
            app.uiSelectedContainer = matched
            resolvedContainerFolder = matched.folderName
        }

        let modeDesc = launchMode.rawValue
        progressHandler?("Launching \(app.displayName)…", "\(modeDesc)\(attachDebug ? " + debug" : "")")

        let result = await LCLiveRuntimeLauncher.launch(
            app: app,
            mode: launchMode,
            attachDebug: attachDebug,
            allowStandaloneRestart: allowStandaloneRestart,
            showFloatingAgentOverlay: showFloatingOverlay
        )

        let modeUsedLabel = result.modeUsed
        let messageText = nonEmptyLaunchMessage(result.message)

        if result.requiresStandaloneConfirmation && !result.ok {
            var lines: [String] = [
                "Standalone launch confirmation required for '\(app.displayName)' (\(app.bundleIdentifier)):"
            ]
            if !messageText.isEmpty {
                lines.append("- detail: \(messageText)")
            }
            lines.append("- mode_requested: \(modeDesc) | mode_used: \(modeUsedLabel)")
            lines.append("- recommendation: Use mode='stage' (with attach_debug=\(attachDebug)) for 100% full-screen live execution with the Floating Agent Overlay and zero process restart, OR ask the user for confirmation and re-run with allow_standalone_restart=true.")
            return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"), isError: true)
        }

        if !result.ok {
            let reason = messageText.isEmpty ? "Unknown launch failure (mode=\(modeUsedLabel))." : messageText
            return errorOutcome("Failed to launch '\(app.displayName)' via \(toolLabel): \(reason)")
        }

        let activeContainer = resolvedContainerFolder ?? app.uiSelectedContainer?.folderName ?? "(auto)"
        var lines: [String] = [
            "Launched '\(app.displayName)' (\(app.bundleIdentifier)) via Smart Launch:",
            "- mode_used: \(modeUsedLabel)",
            "- attach_debug: \(attachDebug)",
            "- floating_overlay: \(showFloatingOverlay)",
            "- container: \(activeContainer)"
        ]
        if let pid = positivePID(result.pid) {
            lines.append("- pid: \(pid)")
        }
        if !messageText.isEmpty {
            lines.append("- status: \(messageText)")
        }
        if modeRaw == "fullscreen" && launchMode == .stage {
            lines.append("- note: Mapped legacy mode='fullscreen' to 'stage' because attach_debug=true and allow_standalone_restart=false (full-screen without restarting LiveContainer).")
        }
        if !urlStr.isEmpty {
            lines.append("- note: Legacy handoff url='\(urlStr)' was supplied; Smart Launch manages the live runtime session directly.")
        }
        if let forceJIT {
            lines.append("- note: Legacy force_jit=\(forceJIT) was supplied; configure per-app JIT in app_update_settings or attach JIT live via debug_inspect(action: 'attach_jit').")
        }
        if attachDebug {
            lines.append("- next: Use debug_status, debug_inspect (ui_tree_rich, heap_choose, object_inspect, notifications_observers, db_list/db_query, fs_list/fs_read), debug_script (JIT-less JS), debug_capture_screenshot, or debug_drive_ui.")
        }
        return LCAgentToolExecutionOutcome(content: lines.joined(separator: "\n"))
    }

    // MARK: - 4. list_running_apps

    @MainActor
    static func executeListRunningApps(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let includeDebug = args["include_debug"]?.boolValue ?? true
        let dockManager = MultitaskDockManager.shared
        let virtualApps = dockManager.apps.filter { $0.view != nil }
        let nativeDict = MultitaskWindowManager.appDict
        let isMultitasking = MultitaskManager.isMultitasking()
        let debugApp = includeDebug ? DataManager.shared.model.activeDebugApp : nil

        var lines: [String] = []
        var seenUUIDs = Set<String>()

        for dockApp in virtualApps {
            seenUUIDs.insert(dockApp.appUUID)
            let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController
            let sceneVC = decoratedVC?.appSceneVC
            let pid = sceneVC?.pid ?? 0
            let running = sceneVC?.isAppRunning ?? false
            let bundleId = sceneVC?.bundleId ?? dockApp.appInfo?.bundleIdentifier() ?? "unknown"
            let dataUUID = sceneVC?.dataUUID ?? dockApp.appUUID
            seenUUIDs.insert(dataUUID)
            let isMaximized = decoratedVC?.isMaximized ?? false
            let isMinimized = (dockApp.view?.isHidden ?? false) || ((dockApp.view?.alpha ?? 1.0) < 0.1)
            let windowState = isMinimized ? "minimized" : (isMaximized ? "maximized" : "floating")
            lines.append("- [virtual] \(dockApp.appName) | bundleId=\(bundleId) | dataUUID=\(dataUUID) | pid=\(pid) | running=\(running) | window=\(windowState)")
        }

        // Fallback: inspect windowHostingView if Multitask dock is disabled/empty while multitasking is active.
        let hostSubviews = dockManager.windowHostingView.subviews
        if virtualApps.isEmpty && isMultitasking {
            for subview in hostSubviews {
                guard let decoratedVC = subview._viewDelegate() as? DecoratedAppSceneViewController,
                      let sceneVC = decoratedVC.appSceneVC,
                      let dataUUID = sceneVC.dataUUID, !dataUUID.isEmpty,
                      seenUUIDs.insert(dataUUID).inserted else {
                    continue
                }
                let title = decoratedVC.title ?? sceneVC.bundleId ?? dataUUID
                let bundleId = sceneVC.bundleId ?? "unknown"
                let isMinimized = subview.isHidden || subview.alpha < 0.1
                let windowState = isMinimized ? "minimized" : (decoratedVC.isMaximized ? "maximized" : "floating")
                lines.append("- [virtual-undocked] \(title) | bundleId=\(bundleId) | dataUUID=\(dataUUID) | pid=\(sceneVC.pid) | running=\(sceneVC.isAppRunning) | window=\(windowState)")
            }
        }

        for (_, info) in nativeDict.sorted(by: { $0.value.displayName.localizedCaseInsensitiveCompare($1.value.displayName) == .orderedAscending }) {
            guard !seenUUIDs.contains(info.dataUUID) else { continue }
            seenUUIDs.insert(info.dataUUID)
            let nativeMatch = findNativeWindowScene(forDataUUID: info.dataUUID)
            let pid = nativeMatch?.viewController?.pid ?? 0
            let running = nativeMatch?.viewController?.isAppRunning ?? false
            lines.append("- [native] \(info.displayName) | bundleId=\(info.bundleId) | dataUUID=\(info.dataUUID) | pid=\(pid) | running=\(running) | window=native_scene")
        }

        let dockNote: String? = (virtualApps.isEmpty && isMultitasking)
            ? "Note: Multitask dock has no virtual window entries while isMultitasking=true (the Multitask dock may be disabled or running in nativeWindow mode; windowHostingView subviews=\(hostSubviews.count))."
            : nil

        if lines.isEmpty {
            var emptyMsg = "No Multitask guest apps are currently running (isMultitasking=\(isMultitasking))."
            if let dockNote { emptyMsg += "\n\(dockNote)" }
            if let debugApp {
                emptyMsg += "\nActive Debug Studio app: \(debugApp.displayName) (\(debugApp.bundleIdentifier))."
            }
            return LCAgentToolExecutionOutcome(content: emptyMsg)
        }

        var header = "Running Multitask guest apps (\(lines.count), isMultitasking=\(isMultitasking)):"
        if let dockNote { header += "\n\(dockNote)" }
        if let debugApp {
            header += "\nActive Debug Studio app: \(debugApp.displayName) (\(debugApp.bundleIdentifier))"
        }
        return LCAgentToolExecutionOutcome(content: header + "\n" + lines.joined(separator: "\n"))
    }

    // MARK: - 5. control_running_app

    @MainActor
    static func executeControlRunningApp(args: [String: LCJSONValue]) async -> LCAgentToolExecutionOutcome {
        let action = trimmedArg(args, "action").lowercased()
        let allowed: Set<String> = ["focus", "minimize", "minimize_all", "terminate"]
        guard allowed.contains(action) else {
            return errorOutcome("Invalid action '\(action)'. Allowed: focus, minimize, minimize_all, terminate.")
        }

        let dockManager = MultitaskDockManager.shared
        let virtualApps = dockManager.apps.filter { $0.view != nil }

        if action == "minimize_all" {
            let count = virtualApps.count
            dockManager.minimizeAllWindows(except: nil)
            if count == 0 && MultitaskManager.isMultitasking() {
                return LCAgentToolExecutionOutcome(
                    content: "No docked virtual Multitask windows were open to minimize (isMultitasking=true; dock may be disabled or using nativeWindow mode, windowHostingView subviews=\(dockManager.windowHostingView.subviews.count))."
                )
            }
            return LCAgentToolExecutionOutcome(
                content: count == 0
                    ? "No virtual Multitask windows were open to minimize."
                    : "Minimized all \(count) virtual Multitask window(s)."
            )
        }

        let dataUUIDArg = trimmedArg(args, "data_uuid")
        let bundleIdArg = trimmedArg(args, "bundle_id")
        let nameArg = trimmedArg(args, "name")
        guard !dataUUIDArg.isEmpty || !bundleIdArg.isEmpty || !nameArg.isEmpty else {
            return errorOutcome("Provide 'data_uuid', 'bundle_id', or 'name' to target a running app for '\(action)'.")
        }

        // Resolve matching containers from installed app if caller gave bundle_id or name.
        var candidateUUIDs = Set<String>()
        if !dataUUIDArg.isEmpty {
            candidateUUIDs.insert(dataUUIDArg)
        }
        if !bundleIdArg.isEmpty || !nameArg.isEmpty {
            if let app = LCAgentToolRegistry.findInstalledApp(
                in: DataManager.shared.model,
                bundleId: bundleIdArg,
                name: nameArg
            ) {
                for c in app.uiContainers {
                    candidateUUIDs.insert(c.folderName)
                }
            }
        }

        // 1. Try Virtual Window (MultitaskDockManager, strictly excluding view == nil native placeholders)
        let matchedDockApp = virtualApps.first { dockApp in
            if !dataUUIDArg.isEmpty && dockApp.appUUID.caseInsensitiveCompare(dataUUIDArg) == .orderedSame {
                return true
            }
            if candidateUUIDs.contains(dockApp.appUUID) {
                return true
            }
            let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController
            let sceneBundle = decoratedVC?.appSceneVC?.bundleId ?? dockApp.appInfo?.bundleIdentifier() ?? ""
            if !bundleIdArg.isEmpty && (sceneBundle.caseInsensitiveCompare(bundleIdArg) == .orderedSame
                                        || sceneBundle.localizedCaseInsensitiveContains(bundleIdArg)) {
                return true
            }
            if !nameArg.isEmpty && (dockApp.appName.caseInsensitiveCompare(nameArg) == .orderedSame
                                    || dockApp.appName.localizedCaseInsensitiveContains(nameArg)) {
                return true
            }
            return false
        }

        if let dockApp = matchedDockApp {
            let uuid = dockApp.appUUID
            let decoratedVC = dockApp.view?._viewDelegate() as? DecoratedAppSceneViewController

            switch action {
            case "focus":
                let ok = dockManager.bringMultitaskViewToFront(uuid: uuid)
                return LCAgentToolExecutionOutcome(
                    content: ok
                        ? "Focused virtual Multitask window for '\(dockApp.appName)' (dataUUID=\(uuid))."
                        : "Could not bring '\(dockApp.appName)' (dataUUID=\(uuid)) to front.",
                    isError: !ok
                )

            case "minimize":
                guard let decoratedVC else {
                    return errorOutcome("Could not locate window controller for '\(dockApp.appName)' (dataUUID=\(uuid)).")
                }
                dockApp.view?.layer.removeAllAnimations()
                decoratedVC.minimizeWindow()
                return LCAgentToolExecutionOutcome(
                    content: "Minimized virtual Multitask window for '\(dockApp.appName)' (dataUUID=\(uuid))."
                )

            case "terminate":
                let pid = decoratedVC?.appSceneVC?.pid ?? 0
                if let decoratedVC {
                    let closeSelector = NSSelectorFromString("closeWindow")
                    if decoratedVC.responds(to: closeSelector) {
                        _ = decoratedVC.perform(closeSelector)
                    } else {
                        decoratedVC.appSceneVC?.terminate()
                        dockManager.removeRunningApp(uuid)
                    }
                } else {
                    dockManager.removeRunningApp(uuid)
                }
                return LCAgentToolExecutionOutcome(
                    content: "Terminated virtual Multitask app '\(dockApp.appName)' (dataUUID=\(uuid), pid=\(pid))."
                )

            default:
                break
            }
        }

        // 2. Try Native Window (MultitaskWindowManager)
        let matchedNative = MultitaskWindowManager.appDict.values.first { info in
            if !dataUUIDArg.isEmpty && info.dataUUID.caseInsensitiveCompare(dataUUIDArg) == .orderedSame {
                return true
            }
            if candidateUUIDs.contains(info.dataUUID) {
                return true
            }
            if !bundleIdArg.isEmpty && (info.bundleId.caseInsensitiveCompare(bundleIdArg) == .orderedSame
                                        || info.bundleId.localizedCaseInsensitiveContains(bundleIdArg)) {
                return true
            }
            if !nameArg.isEmpty && (info.displayName.caseInsensitiveCompare(nameArg) == .orderedSame
                                    || info.displayName.localizedCaseInsensitiveContains(nameArg)) {
                return true
            }
            return false
        }

        if let nativeInfo = matchedNative {
            switch action {
            case "focus":
                let ok = MultitaskWindowManager.openExistingAppWindow(dataUUID: nativeInfo.dataUUID)
                return LCAgentToolExecutionOutcome(
                    content: ok
                        ? "Focused native Multitask window for '\(nativeInfo.displayName)' (dataUUID=\(nativeInfo.dataUUID))."
                        : "Failed to focus native window for '\(nativeInfo.displayName)'.",
                    isError: !ok
                )
            case "minimize":
                return errorOutcome("'\(nativeInfo.displayName)' is running in a native iOS/iPadOS scene window; native windows cannot be minimized programmatically via the virtual dock.")
            case "terminate":
                guard let sceneMatch = findNativeWindowScene(forDataUUID: nativeInfo.dataUUID) else {
                    let stillUsing = MultitaskManager.isUsing(container: nativeInfo.dataUUID)
                    let hint = stillUsing ? "Close it from the system App Switcher or retry once initialized." : "It may already be closed."
                    return errorOutcome("Could not locate a connected UIWindowScene for native window '\(nativeInfo.displayName)' (dataUUID=\(nativeInfo.dataUUID)). \(hint)")
                }
                let pid = sceneMatch.viewController?.pid ?? 0
                sceneMatch.viewController?.terminate()
                let targetUUID = nativeInfo.dataUUID
                UIApplication.shared.requestSceneSessionDestruction(sceneMatch.scene.session, options: nil) { error in
                    NSLog("[LC] Failed to destroy native scene for %@: %@", targetUUID, error.localizedDescription)
                }
                return LCAgentToolExecutionOutcome(
                    content: "Terminated and requested closure of native Multitask window for '\(nativeInfo.displayName)' (dataUUID=\(nativeInfo.dataUUID), pid=\(pid))."
                )
            default:
                break
            }
        }

        // 3. Fallback: undocked virtual windows directly attached to windowHostingView
        if virtualApps.isEmpty && MultitaskManager.isMultitasking() {
            for subview in dockManager.windowHostingView.subviews {
                guard let decoratedVC = subview._viewDelegate() as? DecoratedAppSceneViewController,
                      let sceneVC = decoratedVC.appSceneVC,
                      let uuid = sceneVC.dataUUID, !uuid.isEmpty else { continue }
                let sceneBundle = sceneVC.bundleId ?? ""
                let title = decoratedVC.title ?? sceneBundle
                let matched = (!dataUUIDArg.isEmpty && uuid.caseInsensitiveCompare(dataUUIDArg) == .orderedSame)
                    || candidateUUIDs.contains(uuid)
                    || (!bundleIdArg.isEmpty && (sceneBundle.caseInsensitiveCompare(bundleIdArg) == .orderedSame || sceneBundle.localizedCaseInsensitiveContains(bundleIdArg)))
                    || (!nameArg.isEmpty && (title.caseInsensitiveCompare(nameArg) == .orderedSame || title.localizedCaseInsensitiveContains(nameArg)))
                guard matched else { continue }
                switch action {
                case "focus":
                    subview.isHidden = false
                    subview.alpha = 1.0
                    dockManager.windowHostingView.bringSubviewToFront(subview)
                    return LCAgentToolExecutionOutcome(content: "Focused undocked virtual window '\(title)' (dataUUID=\(uuid)).")
                case "minimize":
                    subview.layer.removeAllAnimations()
                    decoratedVC.minimizeWindow()
                    return LCAgentToolExecutionOutcome(content: "Minimized undocked virtual window '\(title)' (dataUUID=\(uuid)).")
                case "terminate":
                    let pid = sceneVC.pid
                    let closeSelector = NSSelectorFromString("closeWindow")
                    if decoratedVC.responds(to: closeSelector) {
                        _ = decoratedVC.perform(closeSelector)
                    } else {
                        sceneVC.terminate()
                        subview.removeFromSuperview()
                    }
                    return LCAgentToolExecutionOutcome(content: "Terminated undocked virtual window '\(title)' (dataUUID=\(uuid), pid=\(pid)).")
                default:
                    break
                }
            }
            return errorOutcome("No running Multitask app matched data_uuid='\(dataUUIDArg)' bundle_id='\(bundleIdArg)' name='\(nameArg)' (note: Multitask dock appears disabled while isMultitasking=true). Call list_running_apps to see active apps.")
        }

        return errorOutcome("No running Multitask app matched data_uuid='\(dataUUIDArg)' bundle_id='\(bundleIdArg)' name='\(nameArg)'. Call list_running_apps to see active apps.")
    }

    @MainActor
    private static func findNativeWindowScene(forDataUUID dataUUID: String) -> (scene: UIWindowScene, viewController: AppSceneViewController?)? {
        for rawScene in UIApplication.shared.connectedScenes {
            guard let scene = rawScene as? UIWindowScene else { continue }
            if let statusBar = scene.statusBarManager as? LCStatusBarManager,
               let vc = statusBar.nativeWindowViewController,
               vc.dataUUID?.caseInsensitiveCompare(dataUUID) == .orderedSame {
                return (scene, vc)
            }
            for window in scene.windows {
                var visited = Set<ObjectIdentifier>()
                if let vc = findAppSceneViewController(in: window.rootViewController, dataUUID: dataUUID, visited: &visited) {
                    return (scene, vc)
                }
            }
        }
        return nil
    }

    @MainActor
    private static func findAppSceneViewController(
        in root: UIViewController?,
        dataUUID: String,
        visited: inout Set<ObjectIdentifier>
    ) -> AppSceneViewController? {
        guard let root, visited.insert(ObjectIdentifier(root)).inserted else { return nil }
        if let appVC = root as? AppSceneViewController,
           appVC.dataUUID?.caseInsensitiveCompare(dataUUID) == .orderedSame {
            return appVC
        }
        for child in root.children {
            if let found = findAppSceneViewController(in: child, dataUUID: dataUUID, visited: &visited) {
                return found
            }
        }
        if let presented = root.presentedViewController,
           let found = findAppSceneViewController(in: presented, dataUUID: dataUUID, visited: &visited) {
            return found
        }
        return nil
    }
}
