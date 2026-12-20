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

struct LCAppListView : View, LCAppBannerDelegate, LCAppModelDelegate {
    @State var didAppear = false
    // ipa choosing stuff
    @State var choosingIPA = false
    @State var choosingIPAForEdit = false
    @State var choosingIPAForSideload = false
    @State var errorShow = false
    @State var errorInfo = ""

    // manifest plist fetch loading state
    @State private var isFetchingManifest = false
    @State private var cachedSideStoreIcon: UIImage?

    @State var installOptions: [AppReplaceOption] = []
    @StateObject var installReplaceAlert = AlertHelper<AppReplaceOption>()
    
    @State var webViewOpened = false
    @State var webViewURL : URL = URL(string: "about:blank")!
    @StateObject private var webViewUrlInput = InputHelper()
    
    @EnvironmentObject private var downloadManager: LCDownloadManager
    @ObservedObject private var sourcesVM = AltStoreSourcesViewModel.shared
    private let agentManager = LCAgentSessionManager.shared
    private let signerManager = LCSelfSignerManager.shared
    @StateObject private var installUrlInput = InputHelper()
    
    @State private var jitLog = ""
    @StateObject private var jitAlert = YesNoHelper()
    
    @StateObject private var runWhenMultitaskAlert = YesNoHelper()
    
    @StateObject private var generatedIconStyleSelector = AlertHelper<GeneratedIconStyle>()
    
    @State var safariViewOpened = false
    @State var safariViewURL = URL(string: "https://google.com")!
    @State private var didRunAutoCleanOnStartup = false
    
    @State private var navigateTo : AnyView?
    @State private var isNavigationActive = false
    
    @State private var customSortViewPresent = false
    
    @EnvironmentObject private var sharedModel : SharedModel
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
                    LCUtils.openSideStore(delegate: self)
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
                                if signerManager.activeAccount == nil {
                                    openSelfSignerHub()
                                } else {
                                    choosingIPAForSideload = true
                                }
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
            .sheet(isPresented: hubPresentedBinding) {
                LCSelfSignerHubView()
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
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.InstallAppNotification).receive(on: RunLoop.main)) { obj in
                if let obj2 = obj.object as? [String: Any], let installUrl = obj2["url"] as? URL {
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
    
    func onOpenWebViewTapped() async {
        guard let urlToOpen = await webViewUrlInput.open(), urlToOpen != "" else {
            return
        }
        await openWebView(urlString: urlToOpen)
        
    }
    func onAppear() {
        sharedModel.appModelDelegate = self
        for app in sharedModel.apps {
            app.delegate = self
        }
        for app in sharedModel.hiddenApps {
            app.delegate = self
        }
        Task {
            await autoCleanEnabledAppsOnStartup()
        }
        didAppear = true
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

    private func shouldAutoClean(_ app: LCAppModel) -> Bool {
        guard app.uiAutoCleanCacheOnLaunch else { return false }
        // Skip apps with any actively running container.
        let isRunning = app.uiContainers.contains { container in
            MultitaskManager.isUsing(container: container.folderName)
                || LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil
        }
        if isRunning {
            return false
        }
        // Skip apps that have not been launched since the previous auto-clean.
        if let lastClean = app.appInfo.lastAutoCleanDate {
            guard let lastLaunched = app.appInfo.lastLaunched, lastLaunched > lastClean else {
                return false
            }
        }
        return true
    }

    private func performAutoCleanIfNeeded(for app: LCAppModel) async {
        guard shouldAutoClean(app) else { return }
        let summary = await LCCacheCleaner.cleanApp(app, includeIconCache: false)
        if summary.skippedRunningContainers.isEmpty || summary.itemsRemoved > 0 {
            app.appInfo.recordAutoClean(withBytesSaved: summary.bytesFreed)
        }
        app.objectWillChange.send()
    }

    func autoCleanEnabledAppsOnStartup() async {
        if didRunAutoCleanOnStartup {
            return
        }
        didRunAutoCleanOnStartup = true

        let appsToConsider = sharedModel.apps + sharedModel.hiddenApps
        for app in appsToConsider {
            await performAutoCleanIfNeeded(for: app)
        }
    }
    
    
    func openWebView(urlString: String) async {
        guard var urlToOpen = URLComponents(string: urlString), urlToOpen.url != nil else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }
        if urlToOpen.scheme == nil || urlToOpen.scheme! == "" {
            urlToOpen.scheme = "https"
        }
        
        if urlToOpen.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: urlString)
            return
        }
        
        if urlToOpen.scheme != "https" && urlToOpen.scheme != "http" {
            var appToLaunch : LCAppModel? = nil
            var appListsToConsider = [sharedModel.apps]
            if sharedModel.isHiddenAppUnlocked || !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
                appListsToConsider.append(sharedModel.hiddenApps)
            }
            appLoop:
            for appList in appListsToConsider {
                for app in appList {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == urlToOpen.scheme {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
            }


            guard let appToLaunch = appToLaunch else {
                errorInfo = "lc.appList.schemeCannotOpenError %@".localizeWithFormat(urlToOpen.scheme!)
                errorShow = true
                return
            }
            
            if appToLaunch.appInfo.isLocked && !sharedModel.isHiddenAppUnlocked {
                do {
                    if !(try await LCUtils.authenticateUser()) {
                        return
                    }
                } catch {
                    errorInfo = error.localizedDescription
                    errorShow = true
                    return
                }
            }
            
            await performAutoCleanIfNeeded(for: appToLaunch)
            
            do {
                try await appToLaunch.runApp(urlStr: urlToOpen.url!.absoluteString)
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
            
            return
        }
        webViewURL = urlToOpen.url!
        if webViewOpened {
            webViewOpened = false
            try? await Task.sleep(for: .milliseconds(100))
        }
        webViewOpened = true
    }


    
    func startInstallApp(_ fileUrl: URL, forceEdit: Bool = false) async {
        let displayName = fileUrl.deletingPathExtension().lastPathComponent
        downloadManager.enqueueLocalIPAInstall(
            url: fileUrl,
            displayName: displayName.isEmpty ? fileUrl.lastPathComponent : displayName,
            deleteSourceOnFinish: true,
            forceEdit: forceEdit,
            chooseAppToReplace: { @MainActor options in
                self.installOptions = options
                return await self.installReplaceAlert.open()
            }
        )
    }

    func startInstallFromUrl() async {
        guard let installUrlStr = await installUrlInput.open(), installUrlStr.count > 0 else {
            return
        }
        if let url = URL(string: installUrlStr), url.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: installUrlStr)
            return
        }
        await installFromUrl(urlStr: installUrlStr)
    }

    private func isAllowedRemoteScheme(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    func installFromPlist(urlStr: String) async {
        if isFetchingManifest {
            return
        }

        if sharedModel.multiLCStatus == 2 {
            errorInfo = "lc.appList.manageInPrimaryTip".loc
            errorShow = true
            return
        }

        var plistUrlStr = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)

        if plistUrlStr.lowercased().hasPrefix("itms-services://") {
            if let urlComponents = URLComponents(string: plistUrlStr),
               let queryItems = urlComponents.queryItems,
               let urlParam = queryItems.first(where: { $0.name == "url" })?.value {
                plistUrlStr = urlParam
            } else {
                errorInfo = "lc.appList.plistInvalidError".loc
                errorShow = true
                return
            }
        }

        guard let plistUrl = URL(string: plistUrlStr), isAllowedRemoteScheme(plistUrl) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }

        isFetchingManifest = true
        defer { isFetchingManifest = false }

        do {
            let maxManifestBytes = 2 * 1024 * 1024
            var request = URLRequest(url: plistUrl)
            request.timeoutInterval = 30
            let (asyncBytes, response) = try await URLSession.shared.bytes(for: request)

            if let httpResponse = response as? HTTPURLResponse,
               !(200...299).contains(httpResponse.statusCode) {
                errorInfo = "HTTP \(httpResponse.statusCode)"
                errorShow = true
                return
            }

            if response.expectedContentLength > Int64(maxManifestBytes) {
                errorInfo = "Manifest plist exceeds maximum allowed size (2 MB)."
                errorShow = true
                return
            }

            var data = Data()
            data.reserveCapacity(min(max(Int(response.expectedContentLength), 4096), maxManifestBytes))
            for try await byte in asyncBytes {
                if data.count >= maxManifestBytes {
                    errorInfo = "Manifest plist exceeds maximum allowed size (2 MB)."
                    errorShow = true
                    return
                }
                data.append(byte)
            }

            guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let items = plist["items"] as? [[String: Any]],
                  let firstItem = items.first,
                  let assets = firstItem["assets"] as? [[String: Any]] else {
                errorInfo = "lc.appList.plistParseError".loc
                errorShow = true
                return
            }

            var ipaUrlStr: String?
            for asset in assets {
                if let kind = asset["kind"] as? String, kind == "software-package",
                   let url = asset["url"] as? String {
                    ipaUrlStr = url
                    break
                }
            }

            guard let ipaUrlStr,
                  let ipaUrl = URL(string: ipaUrlStr.trimmingCharacters(in: .whitespacesAndNewlines)),
                  isAllowedRemoteScheme(ipaUrl) else {
                errorInfo = ipaUrlStr == nil ? "lc.appList.plistNoIpaError".loc : "lc.appList.urlInvalidError".loc
                errorShow = true
                return
            }

            let metadata = firstItem["metadata"] as? [String: Any]
            let metadataTitle = (metadata?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let metadataVersion = (metadata?["bundle-version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let metadataBundleId = (metadata?["bundle-identifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

            let fallbackName = ipaUrl.deletingPathExtension().lastPathComponent
            let baseName = (metadataTitle?.isEmpty == false) ? metadataTitle! : (fallbackName.isEmpty ? ipaUrl.lastPathComponent : fallbackName)
            let displayName: String
            if let metadataVersion, !metadataVersion.isEmpty {
                displayName = "\(baseName) \(metadataVersion)"
            } else {
                displayName = baseName
            }

            downloadManager.enqueueAppDownload(
                url: ipaUrl,
                displayName: displayName,
                version: (metadataVersion?.isEmpty == false) ? metadataVersion : nil,
                targetAppBundleId: (metadataBundleId?.isEmpty == false) ? metadataBundleId : nil
            )
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func installFromUrl(urlStr: String) async {
        if sharedModel.multiLCStatus == 2 {
            errorInfo = "lc.appList.manageInPrimaryTip".loc
            errorShow = true
            return
        }

        let trimmed = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var installUrl = URL(string: trimmed) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }

        if installUrl.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: trimmed)
            return
        }

        if installUrl.isFileURL {
            let fileExtension = installUrl.pathExtension.lowercased()
            if fileExtension != "ipa" && fileExtension != "tipa" {
                errorInfo = "lc.appList.urlFileIsNotIpaError".loc
                errorShow = true
                return
            }

            let fm = FileManager.default
            var didStartAccessing = false
            if !fm.isReadableFile(atPath: installUrl.path),
               let bookmarkData = LCUtils.appGroupUserDefault.data(forKey: "LCLaunchExtensionFileBookmark") {
                do {
                    var isStale = false
                    let resolvedURL = try URL(
                        resolvingBookmarkData: bookmarkData,
                        options: URL.BookmarkResolutionOptions(rawValue: 1 << 10),
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    )
                    installUrl = resolvedURL
                    didStartAccessing = resolvedURL.startAccessingSecurityScopedResource()
                } catch {
                    errorInfo = "Failed to resolve shared IPA bookmark: \(error.localizedDescription)"
                    errorShow = true
                    return
                }
            }

            if !fm.isReadableFile(atPath: installUrl.path) && !didStartAccessing {
                didStartAccessing = installUrl.startAccessingSecurityScopedResource()
            }

            if !fm.isReadableFile(atPath: installUrl.path) && !didStartAccessing {
                errorInfo = "lc.appList.ipaAccessError".loc
                errorShow = true
                return
            }

            defer {
                if didStartAccessing {
                    installUrl.stopAccessingSecurityScopedResource()
                }
            }

            var shouldDelete = false
            if let documentsDirectory = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
                let inboxURL = documentsDirectory.appendingPathComponent("Inbox")
                shouldDelete = installUrl.deletingLastPathComponent().standardizedFileURL == inboxURL.standardizedFileURL
            }

            let originalName = installUrl.deletingPathExtension().lastPathComponent
            let sourceURLForImport = installUrl
            let moveInsteadOfCopy = shouldDelete

            // Relocate/copy into a sandbox-owned temporary file while security-scoped access is active,
            // then hand off asynchronously to LCDownloadManager.
            let stagedImportURL = fm.temporaryDirectory.appendingPathComponent("LCInstall-\(UUID().uuidString).\(fileExtension)")
            do {
                try await lcRunOffMain {
                    let localFM = FileManager.default
                    if localFM.fileExists(atPath: stagedImportURL.path) {
                        try localFM.removeItem(at: stagedImportURL)
                    }
                    if moveInsteadOfCopy {
                        try localFM.moveItem(at: sourceURLForImport, to: stagedImportURL)
                    } else {
                        try localFM.copyItem(at: sourceURLForImport, to: stagedImportURL)
                    }
                }
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
                return
            }

            downloadManager.enqueueLocalIPAInstall(
                url: stagedImportURL,
                displayName: originalName.isEmpty ? sourceURLForImport.lastPathComponent : originalName,
                deleteSourceOnFinish: true,
                forceEdit: false,
                chooseAppToReplace: { @MainActor options in
                    self.installOptions = options
                    return await self.installReplaceAlert.open()
                }
            )
            return
        }

        guard isAllowedRemoteScheme(installUrl) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }

        downloadManager.enqueueAppDownload(
            url: installUrl,
            displayName: installUrl.deletingPathExtension().lastPathComponent
        )
    }
    
    func removeApp(app: LCAppModel) {
        sharedModel.apps.removeAll { now in
            return app == now
        }
        sharedModel.hiddenApps.removeAll { now in
            return app == now
        }
    }
    
    func changeAppVisibility(app: LCAppModel) {
        let schemes = (app.appInfo.urlSchemes() as? [Any]) ?? []
        if app.appInfo.isHidden {
            sharedModel.apps.removeAll { now in
                return app == now
            }
            if !sharedModel.hiddenApps.contains(app) {
                sharedModel.hiddenApps.append(app)
            }
            if !schemes.isEmpty {
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                    .removeObjects(in: schemes)
            }
        } else {
            sharedModel.hiddenApps.removeAll { now in
                return app == now
            }
            if !sharedModel.apps.contains(app) {
                sharedModel.apps.append(app)
            }
            if !schemes.isEmpty {
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                    .addObjects(from: schemes)
            }
        }
    }
    
    func launchAppWithBundleId(bundleId : String, container : String?, urlStr: String? = nil, forceJIT: Bool? = nil) async {
        if bundleId == "" {
            return
        }
        var appFound : LCAppModel? = nil
        var isFoundAppLocked = false
        for app in sharedModel.apps {
            if app.appInfo.relativeBundlePath == bundleId {
                appFound = app
                if app.appInfo.isLocked {
                    isFoundAppLocked = true
                }
                break
            }
        }
        if appFound == nil && !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
            for app in sharedModel.hiddenApps {
                if app.appInfo.relativeBundlePath == bundleId {
                    appFound = app
                    isFoundAppLocked = true
                    break
                }
            }
        }
        
        if appFound == nil && bundleId == "builtinSideStore" {
            appFound = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared)
        }
        
        if isFoundAppLocked && !sharedModel.isHiddenAppUnlocked {
            do {
                let result = try await LCUtils.authenticateUser()
                if !result {
                    return
                }
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
                return
            }
        }
        
        guard let appFound else {
            errorInfo = "lc.appList.appNotFoundError".loc
            errorShow = true
            return
        }

        await performAutoCleanIfNeeded(for: appFound)

        do {
            try await appFound.runApp(multitask: nil, containerFolderName: container, urlStr: urlStr, forceJIT: forceJIT)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
        
    }
    
    func authenticateUser() async {
        do {
            if !(try await LCUtils.authenticateUser()) {
                return
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
    }
    
    func jitLaunch(appName: String, classicMode: UInt) async {
        await jitLaunch(withScript: "", appName: appName, classicMode: classicMode)
    }

    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async {
        await MainActor.run {
            jitLog = ""
        }
        let enableJITTask = Task {
            let didEnable = await LCUtils.askForJIT(withScript: script, appName: appName, classicMode: classicMode) { newMsg in
                self.jitLog += "\(newMsg)\n"
            }
            let jitEnabler = JITEnablerType.resolved(from: LCUtils.appGroupUserDefault)
            if didEnable && jitEnabler == .builtIn {
                self.jitAlert.close(result: true)
            }
        }
        guard let result = await jitAlert.open(), result else {
            UserDefaults.standard.removeObject(forKey: "selected")
            enableJITTask.cancel()
            return
        }
        LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)

    }
    
    func jitLaunch(withPID pid: Int, withScript script: String? = nil, appName: String) async {
        let jitEnabler = JITEnablerType.resolved(from: LCUtils.appGroupUserDefault)
        if jitEnabler == .builtIn {
            let hostBundleID = Bundle.main.bundleIdentifier ?? "com.kdt.livecontainer"
            await LCBuiltInJITService.shared.attachToLiveProcessWithScript(
                pid: pid,
                bundleID: hostBundleID,
                appName: appName,
                script: script
            )
            if let jitError = LCBuiltInJITService.shared.lastError, !jitError.isEmpty {
                errorInfo = jitError
                errorShow = true
            }
            return
        }

        await MainActor.run {
            let encodedData = script?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)

            if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
                let encoded = encodedData.map { "&script=\($0)" } ?? ""
                if jitEnabler == .StosDebugLC {
                    if sharedModel.apps.contains(where: { app in
                        app.appInfo.urlSchemes().contains("stosdebug") &&
                        (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
                    }) {
                        let safeAppName = appName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? appName
                        if let url = URL(string: "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(safeAppName)&pid=\(pid)&relaunchApp=false&forcePID=true\(encoded)") {
                            Task { await openWebView(urlString: url.absoluteString) }
                        }
                    } else {
                        errorInfo = "StosDebug is not found. Please install it first and switch it to shared app."
                        errorShow = true
                        return
                    }
                } else {
                    let safeAppName = appName.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? appName
                    if let url = URL(string: "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(safeAppName)&pid=\(pid)&forcePID=true\(encoded)") {
                        UIApplication.shared.open(url)
                    }
                }
                return
            }

            let encoded = encodedData.map { "&script-data=\($0)" } ?? ""
            if let url = URL(string: "stikjit://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)&pid=\(pid)\(encoded)") {
                if jitEnabler == .StikJITLC {
                    if sharedModel.apps.contains(where: { app in
                        app.appInfo.urlSchemes().contains("stikjit") &&
                        (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
                    }) {
                        Task { await openWebView(urlString: url.absoluteString) }
                    } else {
                        errorInfo = "StikDebug is not found. Please install it first and switch it to shared app."
                        errorShow = true
                        return
                    }
                } else {
                    UIApplication.shared.open(url)
                }
            }
        }
    }

    func showRunWhenMultitaskAlert() async -> Bool? {
        return await runWhenMultitaskAlert.open()
    }
    
    func installMdm(data: Data) {
        safariViewURL = URL(string:"data:application/x-apple-aspen-config;base64,\(data.base64EncodedString())")!
        safariViewOpened = true
    }
    
    func openNavigationView(view: AnyView) {
        navigateTo = view
        isNavigationActive = true
    }
    
    func promptForGeneratedIconStyle() async -> GeneratedIconStyle? {
        return await generatedIconStyleSelector.open()
    }
    
    func closeNavigationView() {
        isNavigationActive = false
        navigateTo = nil
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }
    
    func handleURL(url : URL) {
        if url.isFileURL {
            Task { await installFromUrl(urlStr: url.absoluteString) }
            return
        }
        
        if url.scheme == "sidestore" && UserDefaults.sideStoreExist() {
            UserDefaults.standard.setValue(url.absoluteString, forKey: "launchAppUrlScheme")
            LCUtils.openSideStore(delegate: self)
            return
        }
        
        if url.host == "open-web-page" || url.host == "open-url" {
            if let urlComponent = URLComponents(url: url, resolvingAgainstBaseURL: false), let queryItem = urlComponent.queryItems?.first {
                if queryItem.value?.isEmpty ?? true {
                    return
                }
                
                if let decodedData = Data(base64Encoded: queryItem.value ?? ""),
                   let decodedUrl = String(data: decodedData, encoding: .utf8) {
                    Task { await openWebView(urlString: decodedUrl) }
                }
            }
        } else if url.host == "livecontainer-launch" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var bundleId : String? = nil
                var containerName : String? = nil
                var forceJIT: Bool? = nil
                var urlStr: String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "bundle-name", let bundleId1 = queryItem.value {
                        bundleId = bundleId1
                    } else if queryItem.name == "container-folder-name", let containerName1 = queryItem.value {
                        containerName = containerName1
                    } else if queryItem.name == "jit", let forceJIT1 = queryItem.value {
                        if forceJIT1 == "true" {
                            forceJIT = true
                        } else if forceJIT1 == "false" {
                            forceJIT = false
                        }
                    } else if queryItem.name == "open-url" {
                        if let decodedData = Data(base64Encoded: queryItem.value ?? ""),
                           let decodedUrl = String(data: decodedData, encoding: .utf8) {
                            urlStr = decodedUrl
                        }
                    }
                }
                if let bundleId, bundleId != "ui"{
                    Task { await launchAppWithBundleId(bundleId: bundleId, container: containerName, urlStr: urlStr, forceJIT: forceJIT) }
                }
            }
        } else if url.host == "install" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var installUrl : String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "url", let installUrl1 = queryItem.value {
                        installUrl = installUrl1
                    }
                }
                if let installUrl {
                    Task { await installFromUrl(urlStr: installUrl) }
                }
            }
        }
    }
    
}

extension View {
    func apply<V: View>(@ViewBuilder _ block: (Self) -> V) -> V { block(self) }
}
