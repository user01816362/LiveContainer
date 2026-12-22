//
//  LCTabView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI

struct LCTabView: View {
    @State private var errorShow = false
    @State private var crashReportShow = false
    @State private var errorInfo = ""

    @EnvironmentObject var sharedModel: SharedModel
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @EnvironmentObject var downloadManager: LCDownloadManager
    @ObservedObject var sourcesViewModel = AltStoreSourcesViewModel.shared
    private let agentManager = LCAgentSessionManager.shared
    private let overlayManager = LCAgentOverlayManager.shared
    @State private var studioDetent: PresentationDetent = .medium
    @State private var shouldToggleMainWindowOpen = false
    @State private var lastPresentedDownloadRequest: LCPendingDownloadPreInstallRequest?
    @State private var handedOffDownloadRequestIds: Set<UUID> = []
    @Environment(\.scenePhase) var scenePhase
    @Environment(\.openWindow) private var openWindow

    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)

    private var isAgentBottomAccessoryEnabled: Bool {
        sharedModel.multiLCStatus != 2
            && !overlayManager.isPresented
            && (agentManager.statusSummary.isRunning || agentManager.statusSummary.hasPendingQuestions)
    }

    private var availableStudioDetents: Set<PresentationDetent> {
        sharedModel.activeStudioSection == .agent ? [.medium, .large] : [.large]
    }

    private var tabDebugAppBinding: Binding<LCAppModel?> {
        Binding(
            get: { sharedModel.isStudioPresented ? nil : sharedModel.activeDebugApp },
            set: { newValue in
                if !sharedModel.isStudioPresented {
                    sharedModel.activeDebugApp = newValue
                }
            }
        )
    }

    var body: some View {
        TabView(selection: $sharedModel.selectedTab) {
            if sharedModel.multiLCStatus != 2 {
                Tab("lc.tabView.sources".loc, systemImage: "books.vertical", value: LCTabIdentifier.sources) {
                    LCSourcesView()
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            LCDownloadPillBar()
                        }
                }
            }

            Tab("lc.tabView.apps".loc, systemImage: "square.stack.3d.up.fill", value: LCTabIdentifier.apps) {
                LCAppListView()
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        LCDownloadPillBar()
                    }
            }
            .badge(sharedModel.multiLCStatus == 2 ? 0 : sourcesViewModel.availableUpdates.count)

            if sharedModel.multiLCStatus != 2 {
                Tab("lc.tabView.modules".loc, systemImage: "wrench.and.screwdriver", value: LCTabIdentifier.modules) {
                    LCModulesView()
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            LCDownloadPillBar()
                        }
                }
            }

            Tab("lc.tabView.settings".loc, systemImage: "gearshape.fill", value: LCTabIdentifier.settings) {
                LCSettingsView()
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        LCDownloadPillBar()
                    }
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory(isEnabled: isAgentBottomAccessoryEnabled) {
            LCAgentStatusAccessoryBar(status: agentManager.statusSummary) {
                sharedModel.activeStudioSection = .agent
                sharedModel.isStudioPresented = true
            }
        }
        .sheet(isPresented: $sharedModel.isStudioPresented) {
            LCStudioHubView()
                .presentationDetents(availableStudioDetents, selection: $studioDetent)
                .presentationDragIndicator(.visible)
                .presentationBackgroundInteraction(
                    sharedModel.activeStudioSection == .agent ? .enabled(upThrough: .medium) : .disabled
                )
                .onAppear {
                    if sharedModel.activeStudioSection != .agent || agentManager.statusSummary.hasPendingQuestions {
                        studioDetent = .large
                    }
                }
        }
        .onChange(of: sharedModel.isStudioPresented) { _, isPresented in
            LCAgentOverlayManager.shared.setTemporarilyHiddenForStudio(isPresented)
            if isPresented {
                agentManager.ensureLoaded()
                if sharedModel.activeStudioSection != .agent || agentManager.statusSummary.hasPendingQuestions {
                    studioDetent = .large
                }
            }
        }
        .fullScreenCover(isPresented: $sharedModel.isBuilderPresented) {
            LCBuilderHubView()
        }
        .onChange(of: sharedModel.isBuilderPresented) { _, isPresented in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                LCAgentOverlayManager.shared.bringToFrontIfNeeded()
            }
            if isPresented {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    LCAgentOverlayManager.shared.bringToFrontIfNeeded()
                }
            }
        }
        .fullScreenCover(isPresented: $sharedModel.isLinuxWorkspacePresented) {
            LCLinuxHubView()
        }
        .onChange(of: sharedModel.isLinuxWorkspacePresented) { _, isPresented in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                LCAgentOverlayManager.shared.bringToFrontIfNeeded()
            }
            if isPresented {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    LCAgentOverlayManager.shared.bringToFrontIfNeeded()
                }
            }
        }
        .onChange(of: sharedModel.activeStudioSection) { _, newSection in
            if newSection != .agent {
                studioDetent = .large
            }
        }
        .onChange(of: agentManager.statusSummary.hasPendingQuestions) { _, hasPending in
            if hasPending {
                studioDetent = .large
            }
        }
        .sheet(item: $downloadManager.pendingPreInstallRequest, onDismiss: {
            if let dismissed = lastPresentedDownloadRequest {
                if handedOffDownloadRequestIds.remove(dismissed.id) == nil {
                    downloadManager.cancelPendingPreInstall(dismissed)
                }
                lastPresentedDownloadRequest = nil
            }
        }) { request in
            LCPackageEditorView(
                session: request.session,
                onCancel: {
                    downloadManager.cancelPendingPreInstall(request)
                },
                onPreInstallReady: { _ in
                    handedOffDownloadRequestIds.insert(request.id)
                    downloadManager.pendingPreInstallRequest = nil
                    Task {
                        try? await Task.sleep(for: .milliseconds(300))
                        await downloadManager.finalizePendingPreInstall(request)
                    }
                }
            )
            .id(request.id)
            .onAppear {
                lastPresentedDownloadRequest = request
            }
        }
        .sheet(isPresented: $downloadManager.isQueueSheetPresented) {
            LCDownloadQueueSheet()
                .environmentObject(downloadManager)
        }
        .fullScreenCover(item: tabDebugAppBinding) { debugApp in
            LCDebugStudioView(appModel: debugApp)
        }
        .alert(downloadManager.alertTitle, item: $downloadManager.alertMessage) { message in
            Button("lc.common.ok".loc, role: .cancel) {}
            Button("lc.common.copy".loc) {
                UIPasteboard.general.string = message
            }
        } message: { message in
            Text(message)
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, action: {})
            Button("lc.common.copy".loc, action: {
                copyError()
            })
        } message: {
            Text(errorInfo)
        }
        .sheet(isPresented: $crashReportShow) {
            NavigationStack {
                ScrollView {
                    Text(errorInfo)
                        .font(.system(size: 12).monospaced())
                        .fixedSize(horizontal: false, vertical: false)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if let log = UserDefaults.lcShared().url(forKey: "LC32BitTranslationLayerLogFile") {
                            ShareLink(item: log)
                        } else {
                            ShareLink(item: errorInfo)
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("lc.common.ok".loc, action: {
                            crashReportShow = false
                        })
                    }
                }
                .navigationTitle("lc.common.error".loc)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .onAppear {
            MultitaskWindowManager.openWindowAction = openWindow
            LCAgentOverlayManager.shared.setTemporarilyHiddenForStudio(sharedModel.isStudioPresented)
        }
        .task {
            MultitaskWindowManager.openWindowAction = openWindow
            closeDuplicatedWindow()
            checkLastLaunchError()
            checkTeamId()
            checkAndSaveBundleId()
            checkGetTaskAllow()
            await LCSelfSignerManager.shared.checkSigningSessionOnLaunch()
        }
        .onChange(of: sharedModel.apps) { _, _ in
            LCLaunchCatalogSync.syncFromSharedModel()
        }
        .onChange(of: sharedModel.hiddenApps) { _, _ in
            LCLaunchCatalogSync.syncFromSharedModel()
        }
        .onReceive(pub) { out in
            if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                if shouldToggleMainWindowOpen {
                    DataManager.shared.model.mainWindowOpened = false
                }
            }
        }
        .onOpenURL { url in
            dispatchURL(url: url)
        }
    }

    func dispatchURL(url: URL) {
        if url.isFileURL {
            sharedModel.selectedTab = .apps
            sharedModel.deepLink = url
            return
        }
        if url.scheme?.lowercased() == "sidestore" {
            sharedModel.selectedTab = .apps
            sharedModel.deepLink = url
            return
        }

        guard let host = url.host?.lowercased() else {
            return
        }

        if sharedModel.multiLCStatus == 2 {
            switch host {
            case "certificate", "source", "builder", "linux", "cli", "terminal", "agent", "studio", "selfsigner":
                return
            default:
                break
            }
        }

        switch host {
        case "install":
            if sharedModel.multiLCStatus != 2,
               let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let installUrlStr = components.queryItems?.first(where: { $0.name == "url" })?.value,
               let installUrl = URL(string: installUrlStr),
               (installUrl.scheme?.lowercased() == "http" || installUrl.scheme?.lowercased() == "https") {
                downloadManager.enqueueAppDownload(
                    url: installUrl,
                    displayName: installUrl.deletingPathExtension().lastPathComponent
                )
                return
            }
            sharedModel.selectedTab = .apps
            sharedModel.deepLink = url
        case "livecontainer-launch", "open-web-page", "open-url":
            sharedModel.selectedTab = .apps
            sharedModel.deepLink = url
        case "certificate":
            sharedModel.selectedTab = .settings
            sharedModel.deepLink = url
        case "source":
            sharedModel.selectedTab = .sources
            sharedModel.deepLink = url
        case "builder":
            var tab: LCBuilderTab = .projects
            var projectId: String? = nil
            var filePath: String? = nil
            var line: Int? = nil
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let queryItems = components.queryItems ?? []
                if let tabRaw = queryItems.first(where: { $0.name.lowercased() == "tab" })?.value?.lowercased(),
                   let parsedTab = LCBuilderTab(rawValue: tabRaw) {
                    tab = parsedTab
                }
                projectId = queryItems.first(where: {
                    let name = $0.name.lowercased()
                    return name == "projectid" || name == "project"
                })?.value
                filePath = queryItems.first(where: {
                    let name = $0.name.lowercased()
                    return name == "filepath" || name == "file"
                })?.value
                if let lineRaw = queryItems.first(where: { $0.name.lowercased() == "line" })?.value {
                    line = Int(lineRaw)
                }
                if filePath != nil && queryItems.first(where: { $0.name.lowercased() == "tab" }) == nil {
                    tab = .editor
                }
            }
            sharedModel.openBuilder(tab: tab, projectId: projectId, filePath: filePath, line: line)
        case "linux", "cli", "terminal":
            var tab: LCLinuxTab = .terminal
            var workingDirectory: String? = nil
            var command: String? = nil
            var urlParam: String? = nil
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let queryItems = components.queryItems ?? []
                if let tabRaw = queryItems.first(where: { $0.name.lowercased() == "tab" })?.value?.lowercased(),
                   let parsedTab = LCLinuxTab(rawValue: tabRaw) {
                    tab = parsedTab
                }
                workingDirectory = queryItems.first(where: {
                    let name = $0.name.lowercased()
                    return name == "cwd" || name == "dir" || name == "workingdirectory" || name == "path"
                })?.value
                command = queryItems.first(where: {
                    let name = $0.name.lowercased()
                    return name == "cmd" || name == "command"
                })?.value
                urlParam = queryItems.first(where: { $0.name.lowercased() == "url" })?.value
            }
            sharedModel.openLinuxWorkspace(tab: tab, workingDirectory: workingDirectory, command: command, url: urlParam)
        case "agent", "studio":
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let queryItems = components.queryItems ?? []
                if let sectionRaw = queryItems.first(where: { $0.name.lowercased() == "section" })?.value?.lowercased() {
                    switch sectionRaw {
                    case "ide", "builder":
                        let projectId = queryItems.first(where: {
                            let name = $0.name.lowercased()
                            return name == "projectid" || name == "project"
                        })?.value
                        let filePath = queryItems.first(where: {
                            let name = $0.name.lowercased()
                            return name == "filepath" || name == "file"
                        })?.value
                        sharedModel.openBuilder(
                            tab: filePath != nil ? .editor : .projects,
                            projectId: projectId,
                            filePath: filePath
                        )
                        return
                    case "dumps":
                        sharedModel.activeStudioSection = .dumps
                        studioDetent = .large
                    default:
                        sharedModel.activeStudioSection = .agent
                    }
                } else {
                    sharedModel.activeStudioSection = .agent
                }
                let prompt = queryItems.first(where: { $0.name.lowercased() == "prompt" })?.value
                let floatingRaw = queryItems.first(where: { $0.name.lowercased() == "floating" })?.value?.lowercased()
                if floatingRaw == "1" || floatingRaw == "true" {
                    sharedModel.openAgent(prompt: prompt, floating: true)
                    return
                }
                if let prompt, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    sharedModel.studioInitialPrompt = prompt
                }
            } else {
                sharedModel.activeStudioSection = .agent
            }
            sharedModel.isStudioPresented = true
        case "selfsigner":
            LCSelfSignerManager.shared.handleDeepLinkURL(url)
        default:
            return
        }
    }

    func closeDuplicatedWindow() {
        if let session = sceneDelegate.window?.windowScene?.session, DataManager.shared.model.mainWindowOpened {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { e in
                print(e)
            }
        } else {
            shouldToggleMainWindowOpen = true
        }
        DataManager.shared.model.mainWindowOpened = true
    }

    func checkLastLaunchError() {
        var errorStr = UserDefaults.standard.string(forKey: "error")

        if errorStr == nil && UserDefaults.standard.bool(forKey: "SigningInProgress") {
            errorStr = "lc.signer.crashDuringSignErr".loc
            UserDefaults.standard.removeObject(forKey: "SigningInProgress")
        }

        guard let errorStr else {
            return
        }
        UserDefaults.standard.removeObject(forKey: "error")
        errorInfo = errorStr
        crashReportShow = true
    }

    func copyError() {
        UIPasteboard.general.string = errorInfo
    }

    func checkTeamId() {
        if let certificateTeamId = UserDefaults.standard.string(forKey: "LCCertificateTeamId") {
            if DataManager.shared.model.multiLCStatus != 2 {
                return
            }

            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if certificateTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
            return
        }

        guard let currentTeamId = LCSharedUtils.teamIdentifier() else {
            print("Failed to determine team id.")
            return
        }

        if DataManager.shared.model.multiLCStatus == 2 {
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if currentTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
        }
        UserDefaults.standard.set(currentTeamId, forKey: "LCCertificateTeamId")
    }

    func checkAndSaveBundleId() {
        if DataManager.shared.model.multiLCStatus == 2 {
            let scheme = UserDefaults.lcAppUrlScheme() ?? ""
            LCUtils.appGroupUserDefault.set(Bundle.main.bundleIdentifier, forKey: "LCBundleID.\(scheme)")
        }

        if UserDefaults.standard.bool(forKey: "LCBundleIdChecked") {
            return
        }

        guard let task = SecTaskCreateFromSelf(nil) else {
            errorInfo = "Unable to determine application-identifier"
            errorShow = true
            return
        }
        defer { Unmanaged<CFTypeRef>.fromOpaque(task).release() }

        guard let value = SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil),
              let appIdentifier = value.takeRetainedValue() as? String else {
            errorInfo = "Unable to determine application-identifier"
            errorShow = true
            return
        }

        guard let bundleId = Bundle.main.bundleIdentifier else {
            return
        }

        var correctBundleId = ""
        if appIdentifier.count > 11 {
            let startIndex = appIdentifier.index(appIdentifier.startIndex, offsetBy: 11)
            correctBundleId = String(appIdentifier[startIndex...])
        }

        if bundleId != correctBundleId {
            errorInfo = "lc.settings.bundleIdMismatch %@ %@".localizeWithFormat(bundleId, correctBundleId)
            errorShow = true
        }
        UserDefaults.standard.set(true, forKey: "LCBundleIdChecked")
    }

    func checkGetTaskAllow() {
        guard let task = SecTaskCreateFromSelf(nil) else {
            errorInfo = "lc.settings.notDevCert".loc
            errorShow = true
            return
        }
        defer { Unmanaged<CFTypeRef>.fromOpaque(task).release() }

        guard let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil),
              (value.takeRetainedValue() as? NSNumber)?.boolValue ?? false else {
            errorInfo = "lc.settings.notDevCert".loc
            errorShow = true
            return
        }
    }
}
