//
//  ContentView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Combine
import SwiftUI
import UniformTypeIdentifiers

@MainActor
class SearchContext: ObservableObject {
    @Published var query: String = "" {
        didSet {
            scheduleDebounce()
        }
    }
    @Published var debouncedQuery: String = ""
    @Published var isTyping: Bool = false

    private var debounceTask: Task<Void, Never>?

    private func scheduleDebounce() {
        debounceTask?.cancel()
        let currentQuery = query
        debounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.isTyping = true
            self.debouncedQuery = currentQuery
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self.isTyping = false
        }
    }

    deinit {
        debounceTask?.cancel()
    }
}

struct AppReplaceOption : Hashable, Sendable {
    var isReplace: Bool
    var nameOfFolderToInstall: String
    var appToReplace: LCAppModel?
    var existingVersion: String? = nil
    var incomingVersion: String? = nil
    var isDowngrade: Bool = false
}

private enum LCStoreHandoff {
    case importIPA(LCStoreHubView.Destination)
    case decryptedIPA(URL, LCStoreHubView.Destination)
}

struct LCAppListView : View, LCAppBannerDelegate, LCAppModelDelegate {
    @State var didAppear = false
    // ipa choosing stuff
    @State private var showingStore = false
    @State private var storeHandoff: LCStoreHandoff?
    @State private var queuedStoreDeviceIPAURL: URL?
    @State private var isInstallingQueuedStoreIPA = false
    @State var choosingIPA = false
    @State var choosingIPAForEdit = false
    @State var choosingIPAForSideload = false
    @State var errorShow = false
    @State var errorInfo = ""

    // manifest plist fetch loading state
    @State var isFetchingManifest = false
    @State private var cachedSideStoreIcon: UIImage?

    @State var installOptions: [AppReplaceOption] = []
    @StateObject var installReplaceAlert = AlertHelper<AppReplaceOption>()
    
    @State var webViewOpened = false
    @State var webViewURL : URL = URL(string: "about:blank")!
    @StateObject var webViewUrlInput = InputHelper()
    
    @EnvironmentObject var downloadManager: LCDownloadManager
    @ObservedObject private var sourcesVM = AltStoreSourcesViewModel.shared
    private let agentManager = LCAgentSessionManager.shared
    private let signerManager = LCSelfSignerManager.shared
    @StateObject var installUrlInput = InputHelper()
    
    @State var jitLog = ""
    @StateObject var jitAlert = YesNoHelper()
    
    @StateObject var runWhenMultitaskAlert = YesNoHelper()
    
    @StateObject var generatedIconStyleSelector = AlertHelper<GeneratedIconStyle>()
    
    @State var safariViewOpened = false
    @State var safariViewURL = URL(string: "https://google.com")!
    @State var didRunAutoCleanOnStartup = false
    
    @State var navigateTo : AnyView?
    @State var isNavigationActive = false
    
    @State private var customSortViewPresent = false
    
    @EnvironmentObject var sharedModel : SharedModel
    @EnvironmentObject private var sharedAppSortManager : LCAppSortManager
    
    @AppStorage("LCMultitaskMode", store: LCUtils.appGroupUserDefault) var multitaskMode: MultitaskMode = .virtualWindow
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) private var darkModeIcon = false
    
    @State private var isViewAppeared = false
    
    @StateObject var searchContext: SearchContext = SearchContext()
    var sortedApps: [LCAppModel] {
        return sharedAppSortManager.sortedApps
    }
    
    var sortedHiddenApps: [LCAppModel] {
        return sharedAppSortManager.sortedHiddenApps
    }
    
    var filteredApps: [LCAppModel] {
        let apps = sortedApps
        if searchContext.debouncedQuery.isEmpty {
            return apps
        } else {
            return apps.filter { app in
                app.appInfo.displayName().localizedCaseInsensitiveContains(searchContext.debouncedQuery) ||
                app.appInfo.bundleIdentifier()!.localizedCaseInsensitiveContains(searchContext.debouncedQuery)
            }
        }
    }
    
    var filteredHiddenApps: [LCAppModel] {
        let apps = sortedHiddenApps
        if searchContext.debouncedQuery.isEmpty || !sharedModel.isHiddenAppUnlocked {
            return apps
        } else {
            return apps.filter { app in
                app.appInfo.displayName().localizedCaseInsensitiveContains(searchContext.debouncedQuery) ||
                app.appInfo.bundleIdentifier()!.localizedCaseInsensitiveContains(searchContext.debouncedQuery)
            }
        }
    }
    
    var body: some View {
        applySheetsAndLifecycle(
            applyAlerts(
                NavigationStack {
                    appListScrollView
                }
                .lcResultToast(payload: selfSignerResultBannerBinding)
            )
        )
    }

    @ViewBuilder
    private var updatesReadyBanner: some View {
        if !sourcesVM.availableUpdates.isEmpty && sharedModel.multiLCStatus != 2 {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("lc.appBanner.updatesReady %lld".localizeWithFormat(sourcesVM.availableUpdates.count))
                        .font(.subheadline.weight(.semibold))
                    Text(sourcesVM.availableUpdates.map(\.installedApp.displayName).joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("lc.appBanner.updateAll".loc) {
                    sourcesVM.enqueueUpdateAll()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color(uiColor: .separator).opacity(0.35), lineWidth: 0.5)
            }
            .padding(.horizontal)
            .padding(.top, 8)
        }
    }

    private var visibleAppsSection: some View {
        LazyVStack {
            ForEach(filteredApps, id: \.self) { app in
                LCAppBanner(appModel: app, delegate: self, updateCandidate: sourcesVM.updateCandidate(for: app))
            }
            .transition(.scale)
        }
        .padding()
        .animation(searchContext.isTyping ? nil : .easeInOut, value: filteredApps)
    }

    @ViewBuilder
    private var strictHiddenAppsView: some View {
        if sharedModel.isHiddenAppUnlocked {
            LazyVStack {
                HStack {
                    Text("lc.appList.hiddenApps".loc)
                        .font(.system(.title2).bold())
                    Spacer()
                }

                ForEach(filteredHiddenApps, id: \.self) { app in
                    LCAppBanner(appModel: app, delegate: self, updateCandidate: sourcesVM.updateCandidate(for: app))
                }
                .transition(.scale)
            }
            .padding()
            .transition(.opacity)
            .animation(searchContext.isTyping ? nil : .easeInOut, value: filteredHiddenApps)

            if sharedModel.hiddenApps.count == 0 {
                Text("lc.appList.hideAppTip".loc)
                    .foregroundStyle(.gray)
            }
        }
    }

    private var regularHiddenAppsView: some View {
        LazyVStack {
            HStack {
                Text("lc.appList.hiddenApps".loc)
                    .font(.system(.title2).bold())
                Spacer()
            }
            ForEach(filteredHiddenApps, id: \.self) { app in
                if sharedModel.isHiddenAppUnlocked {
                    LCAppBanner(appModel: app, delegate: self, updateCandidate: sourcesVM.updateCandidate(for: app))
                } else {
                    LCAppSkeletonBanner()
                        .onTapGesture {
                            Task { await authenticateUser() }
                        }
                }
            }
            .animation(.easeInOut, value: sharedModel.isHiddenAppUnlocked)
        }
        .padding()
        .animation(searchContext.isTyping ? nil : .easeInOut, value: filteredHiddenApps)
    }

    private var visibleAppCount: Int {
        sharedModel.isHiddenAppUnlocked ? filteredApps.count + filteredHiddenApps.count : filteredApps.count
    }

    private var appCounterText: String {
        let count = visibleAppCount
        if count > 0 || searchContext.debouncedQuery != "" {
            return "lc.appList.appCounter %lld".localizeWithFormat(count)
        } else if sharedModel.multiLCStatus == 2 {
            return "lc.appList.convertToSharedToShowInLC2".loc
        } else {
            return "lc.appList.installTip".loc
        }
    }

    private var appCounterFooter: some View {
        Text(appCounterText)
            .padding(.horizontal)
            .foregroundStyle(.gray)
            .animation(searchContext.isTyping ? nil : .easeInOut, value: visibleAppCount)
            .onTapGesture(count: 3) {
                Task { await authenticateUser() }
            }
    }

    private var hiddenAppsSection: some View {
        VStack {
            if LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
                strictHiddenAppsView
            } else if sharedModel.hiddenApps.count > 0 {
                regularHiddenAppsView
            }
            appCounterFooter
        }
        .animation(searchContext.isTyping ? nil : .easeInOut, value: LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding"))
    }

    private var appListScrollView: some View {
        ScrollView {
            if sharedModel.multiLCStatus != 2 && searchContext.query.isEmpty {
                LCSelfSignerExpiryBanner()
            }
            updatesReadyBanner
            visibleAppsSection
            hiddenAppsSection

            if sharedModel.multiLCStatus == 2 {
                Text("lc.appList.manageInPrimaryTip".loc)
                    .foregroundStyle(.gray)
                    .padding()
            }
        }
        .onAppear {
            if !didAppear {
                onAppear()
            }
        }
        .task(id: darkModeIcon) {
            guard UserDefaults.sideStoreExist() else {
                cachedSideStoreIcon = nil
                return
            }
            cachedSideStoreIcon = BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(darkModeIcon)
        }
        .navigationTitle("lc.appList.myApps".loc)
        .navigationDestination(isPresented: $isNavigationActive) {
            if let navigateTo {
                navigateTo
            }
        }
        .toolbar {
            appListToolbar
        }
    }

    private func openStudioHub() {
        if agentManager.statusSummary.hasPendingQuestions {
            sharedModel.activeStudioSection = .agent
        }
        sharedModel.isStudioPresented = true
    }

    private func finishStoreSelection() {
        let handoff = storeHandoff
        storeHandoff = nil
        guard sharedModel.multiLCStatus != 2, let handoff else { return }
        switch handoff {
        case .importIPA(.guest):
            choosingIPA = true
        case .importIPA(.device):
            startDeviceImport()
        case .decryptedIPA(let url, .guest):
            Task { await startInstallApp(url, forceEdit: false, deleteSourceOnFinish: false) }
        case .decryptedIPA(let url, .device):
            queuedStoreDeviceIPAURL = url
            signerManager.activeHubSection = .overview
            signerManager.isHubPresented = true
            if signerManager.activeAccount != nil && signerManager.canRunDeviceTunnelOperation {
                resumeQueuedStoreDeviceIPA()
            }
        }
    }

    @MainActor
    private func resumeQueuedStoreDeviceIPA() {
        guard signerManager.activeAccount != nil,
              !isInstallingQueuedStoreIPA,
              signerManager.canRunDeviceTunnelOperation,
              let url = queuedStoreDeviceIPAURL else { return }
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
            queuedStoreDeviceIPAURL = nil
            signerManager.lastError = "lc.store.decrypt.queuedIPAUnavailable".loc
            return
        }

        signerManager.activeHubSection = .overview
        signerManager.isHubPresented = true
        isInstallingQueuedStoreIPA = true
        Task { @MainActor in
            defer { isInstallingQueuedStoreIPA = false }
            do {
                _ = try await signerManager.sideloadIPA(from: url)
                if queuedStoreDeviceIPAURL == url {
                    queuedStoreDeviceIPAURL = nil
                }
            } catch {
                // Keep the queued file available for an explicit retry.
            }
        }
    }

    private func startDeviceImport() {
        if signerManager.activeAccount == nil {
            openSelfSignerHub()
        } else {
            choosingIPAForSideload = true
        }
    }

    private func openSelfSignerHub() {
        signerManager.activeHubSection = .overview
        signerManager.isHubPresented = true
    }

    @ToolbarContentBuilder
    private var appListToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            if UserDefaults.sideStoreExist() {
                let iconSize = min(24, max(20, UIFont.preferredFont(forTextStyle: .body).lineHeight))
                Button {
                    LCUtils.openSideStoreWithLoopbackCheck(delegate: self)
                } label: {
                    if let cachedSideStoreIcon {
                        IconImageView(icon: cachedSideStoreIcon)
                            .frame(width: iconSize, height: iconSize)
                    } else {
                        Image(systemName: "arrow.up.forward.app")
                            .frame(width: iconSize, height: iconSize)
                    }
                }
                .accessibilityLabel("Open SideStore")
                .accessibilityShowsLargeContentViewer {
                    Label("Open SideStore", systemImage: "arrow.up.forward.app")
                }
            }

            if sharedModel.multiLCStatus != 2 {
                LCAgentTopBarButton {
                    openStudioHub()
                }

                LCTopBarStatusButton(
                    systemImage: "storefront",
                    accessibilityLabelText: "lc.store.title".loc,
                    accessibilityHintText: "lc.store.topBarHint".loc,
                    largeContentTitle: "lc.store.title".loc
                ) { showingStore = true }

                LCSelfSignerTopBarButton {
                    openSelfSignerHub()
                }
            }
        }
        .visibilityPriority(.high)

        ToolbarItem(placement: .topBarTrailing) {
            Button("lc.appList.openLink".loc, systemImage: "link", action: {
                Task { await onOpenWebViewTapped() }
            })
        }
        .visibilityPriority(.low)

        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Picker("Sort by", selection: $sharedAppSortManager.appSortType) {
                    ForEach(AppSortType.allCases, id: \.self) { sortType in
                        Label(sortType.displayName, systemImage: sortType.systemImage)
                            .tag(sortType)
                    }
                }
                .onChange(of: sharedAppSortManager.appSortType) { _, _ in
                    if sharedAppSortManager.appSortType == .custom {
                        customSortViewPresent = true
                    }
                }
                if sharedAppSortManager.appSortType == .custom {
                    Divider()

                    Button {
                        customSortViewPresent = true
                    } label: {
                        Label("lc.appList.sort.customManage".loc, systemImage: "slider.horizontal.3")
                    }
                }
            } label: {
                Label("Sort by", systemImage: "line.3.horizontal.decrease.circle")
            }
        }
        .visibilityPriority(.low)

        ToolbarItem(placement: .topBarPinnedTrailing) {
            if sharedModel.multiLCStatus != 2 {
                if !isFetchingManifest {
                    Menu {
                        Section("LiveContainer") {
                            Button("lc.appList.installFromIpa".loc, systemImage: "doc.badge.plus", action: {
                                choosingIPA = true
                            })
                            Button("lc.appList.installAndEditIpa".loc, systemImage: "slider.horizontal.2.square.on.square", action: {
                                choosingIPAForEdit = true
                            })
                            Button("lc.appList.installFromUrl".loc, systemImage: "link.badge.plus", action: {
                                Task { await startInstallFromUrl() }
                            })
                        }
                        Section("Device (Signed)") {
                            Button {
                                startDeviceImport()
                            } label: {
                                Label("Sideload IPA to Device", systemImage: "plus.app")
                            }
                        }
                    } label: {
                        Label("add", systemImage: "plus")
                    }
                } else {
                    ProgressView().progressViewStyle(.circular).padding(.horizontal, 8)
                }
            }
        }
    }

    private func applyAlerts<Content: View>(_ content: Content) -> some View {
        content
            .alert("lc.common.error".loc, isPresented: $errorShow) {
                Button("lc.common.ok".loc, action: {
                })
                Button("lc.common.copy".loc, action: {
                    copyError()
                })
            } message: {
                Text(errorInfo)
            }
            .betterFileImporter(isPresented: $choosingIPA, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
                guard let fileUrl = fileUrls.first else { return }
                Task { await startInstallApp(fileUrl, forceEdit: false) }
            }, onDismiss: {
                choosingIPA = false
            })
            .betterFileImporter(isPresented: $choosingIPAForEdit, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
                guard let fileUrl = fileUrls.first else { return }
                Task { await startInstallApp(fileUrl, forceEdit: true) }
            }, onDismiss: {
                choosingIPAForEdit = false
            })
            .betterFileImporter(isPresented: $choosingIPAForSideload, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
                guard let fileUrl = fileUrls.first else { return }
                Task {
                    signerManager.activeHubSection = .overview
                    signerManager.isHubPresented = true
                    do {
                        _ = try await signerManager.sideloadIPA(from: fileUrl)
                    } catch {
                        // Error already scrubbed and recorded by LCSelfSignerManager.handleOperationError(_:).
                    }
                }
            }, onDismiss: {
                choosingIPAForSideload = false
            })
            .alert("lc.appList.installation".loc, isPresented: $installReplaceAlert.show) {
                ForEach(installOptions, id: \.self) { installOption in
                    Button(role: installOption.isReplace ? .destructive : nil, action: {
                        installReplaceAlert.close(result: installOption)
                    }, label: {
                        Text(replaceOptionButtonTitle(for: installOption))
                    })
                }
                Button(role: .cancel, action: {
                    installReplaceAlert.close(result: nil)
                }, label: {
                    Text("lc.appList.abortInstallation".loc)
                })
            } message: {
                Text(replaceAlertMessage)
            }
            .alert("lc.webView.runApp".loc, isPresented: $runWhenMultitaskAlert.show) {
                Button(role: .destructive) {
                    runWhenMultitaskAlert.close(result: true)
                } label: {
                    Text("lc.common.continue".loc)
                }
                Button("lc.common.cancel".loc, role: .cancel) {
                    runWhenMultitaskAlert.close(result: false)
                }
            } message: {
                Text("lc.appBanner.confirmRunWhenMultitasking".loc)
            }
            .alert("lc.appList.generatedIconStyleSelector.title".loc, isPresented: $generatedIconStyleSelector.show) {
                Button {
                    generatedIconStyleSelector.close(result: .Light)
                } label: {
                    Text("lc.appList.generatedIconStyleSelector.light".loc)
                }
                Button {
                    generatedIconStyleSelector.close(result: .Dark)
                } label: {
                    Text("lc.appList.generatedIconStyleSelector.dark".loc)
                }
                Button {
                    generatedIconStyleSelector.close(result: .Original)
                } label: {
                    Text("lc.appList.generatedIconStyleSelector.original".loc)
                }
                Button("lc.common.cancel".loc, role: .cancel) {
                    generatedIconStyleSelector.close(result: nil)
                }
            }
            .textFieldAlert(
                isPresented: $webViewUrlInput.show,
                title: "lc.appList.enterUrlTip".loc,
                text: $webViewUrlInput.initVal,
                placeholder: "scheme://",
                action: { newText in
                    webViewUrlInput.close(result: newText)
                },
                actionCancel: { _ in
                    webViewUrlInput.close(result: nil)
                }
            )
            .textFieldAlert(
                isPresented: $installUrlInput.show,
                title: "lc.appList.installUrlInputTip".loc,
                text: $installUrlInput.initVal,
                placeholder: "https://",
                action: { newText in
                    installUrlInput.close(result: newText)
                },
                actionCancel: { _ in
                    installUrlInput.close(result: nil)
                }
            )
    }

    private func replaceOptionButtonTitle(for option: AppReplaceOption) -> String {
        guard option.isReplace else {
            return "lc.appList.installAsNew".loc
        }
        let appName = option.appToReplace?.displayName ?? option.nameOfFolderToInstall
        if let existing = option.existingVersion, let incoming = option.incomingVersion {
            let prefix = option.isDowngrade ? "Downgrade" : "Replace"
            return "\(prefix) \(appName) (v\(existing) → v\(incoming))"
        }
        return "Replace \(appName)"
    }

    private var replaceAlertMessage: String {
        let replaceOptions = installOptions.filter(\.isReplace)
        if let downgradeOption = replaceOptions.first(where: \.isDowngrade),
           let existing = downgradeOption.existingVersion,
           let incoming = downgradeOption.incomingVersion {
            let name = downgradeOption.appToReplace?.displayName ?? downgradeOption.nameOfFolderToInstall
            return "Downgrade: v\(existing) → v\(incoming) for \(name). Replacing with an older version may affect existing app data.\n\n\("lc.appList.installReplaceTip".loc)"
        }
        if replaceOptions.count == 1,
           let single = replaceOptions.first,
           let existing = single.existingVersion,
           let incoming = single.incomingVersion {
            let name = single.appToReplace?.displayName ?? single.nameOfFolderToInstall
            return "\(name): v\(existing) → v\(incoming)\n\n\("lc.appList.installReplaceTip".loc)"
        }
        return "lc.appList.installReplaceTip".loc
    }

    private var selfSignerResultBannerBinding: Binding<LCResultBannerPayload?> {
        Binding(
            get: {
                guard sharedModel.multiLCStatus != 2,
                      !signerManager.isHubPresented,
                      sharedModel.selectedTab == .apps else {
                    return nil
                }
                return signerManager.activeResultBanner
            },
            set: { newValue in
                signerManager.activeResultBanner = newValue
            }
        )
    }

    private var hubPresentedBinding: Binding<Bool> {
        Binding(
            get: { signerManager.isHubPresented },
            set: { signerManager.isHubPresented = $0 }
        )
    }

    private var standaloneSignInSheetBinding: Binding<Bool> {
        Binding(
            get: { signerManager.isSignInSheetPresented && !signerManager.isHubPresented && sharedModel.selectedTab == .apps },
            set: { signerManager.isSignInSheetPresented = $0 }
        )
    }

    private func applySheetsAndLifecycle<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $jitAlert.show, onDismiss: {
                jitAlert.close(result: false)
            }) {
                JITEnablingModal
            }
            .onChange(of: jitAlert.show) { _, newValue in
                sharedModel.isJITModalOpen = newValue
            }
            .fullScreenCover(isPresented: $webViewOpened) {
                LCWebView(url: $webViewURL, isPresent: $webViewOpened, itmsServicesHandler: { urlStr in
                    await installFromPlist(urlStr: urlStr)
                })
            }
            .fullScreenCover(isPresented: $safariViewOpened) {
                SafariView(url: $safariViewURL)
            }
            .sheet(isPresented: $customSortViewPresent) {
                LCCustomSortView()
            }
            .sheet(isPresented: $showingStore, onDismiss: finishStoreSelection) {
                LCStoreHubView { destination in
                    storeHandoff = .importIPA(destination)
                    showingStore = false
                } installDecrypted: { url, destination in
                    storeHandoff = .decryptedIPA(url, destination)
                    showingStore = false
                }
                .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: hubPresentedBinding) {
                LCSelfSignerHubView(
                    queuedStoreIPAURL: queuedStoreDeviceIPAURL,
                    isInstallingQueuedStoreIPA: isInstallingQueuedStoreIPA,
                    resumeQueuedStoreIPA: resumeQueuedStoreDeviceIPA,
                    cancelQueuedStoreIPA: { queuedStoreDeviceIPAURL = nil }
                )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: standaloneSignInSheetBinding) {
                LCSelfSignerSignInSheet()
            }
            .onAppear {
                if !isViewAppeared {
                    isViewAppeared = true
                    if let webpageUrlStr = UserDefaults.standard.string(forKey: "webPageToOpen") {
                        Task { await openWebView(urlString: webpageUrlStr) }
                        UserDefaults.standard.set(nil, forKey: "webPageToOpen")
                    }

                    guard sharedModel.selectedTab == .apps, let link = sharedModel.deepLink else { return }
                    sharedModel.deepLink = nil
                    handleURL(url: link)
                }
            }
            .onChange(of: sharedModel.deepLink) { _, link in
                guard sharedModel.selectedTab == .apps, let link else { return }
                sharedModel.deepLink = nil
                handleURL(url: link)
            }
            .onDrop(of: [.url], isTargeted: nil) { providers in
                guard let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: Notification.Name("LC.OpenDroppedWebURL"), object: url)
                    }
                }
                return true
            }
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("LC.OpenDroppedWebURL")).receive(on: RunLoop.main)) { note in
                guard let url = note.object as? URL else { return }
                Task { @MainActor in
                    guard let urlToOpen = await webViewUrlInput.open(initVal: url.absoluteString), !urlToOpen.isEmpty else {
                        return
                    }
                    await openWebView(urlString: urlToOpen)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.InstallAppNotification).receive(on: RunLoop.main)) { note in
                if let obj2 = note.object as? [String: Any], let installUrl = obj2["url"] as? URL {
                    Task { await installFromUrl(urlStr: installUrl.absoluteString) }
                }
            }
            .searchable(text: $searchContext.query)
    }
    
    var JITEnablingModal : some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    Text("lc.appBanner.waitForJitMsg".loc)
                        .padding(.vertical)
                        .id(0)
                    
                    HStack {
                        Text(jitLog)
                            .font(.system(size: 12).monospaced())
                            .fixedSize(horizontal: false, vertical: false)
                            .textSelection(.enabled)
                        Spacer()
                    }
                    
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .onAppear {
                    proxy.scrollTo(0)
                }
            }
            .navigationTitle("lc.appBanner.waitForJitTitle".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("lc.common.cancel".loc, role: .cancel) {
                        jitAlert.close(result: false)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        jitAlert.close(result: true)
                    } label: {
                        Text("lc.appBanner.jitLaunchNow".loc)
                    }
                }
            }
        }
    }
}

extension View {
    func apply<V: View>(@ViewBuilder _ block: (Self) -> V) -> V { block(self) }
}
