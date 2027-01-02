//
//  LCSettingsView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

enum JITEnablerType : Int, CaseIterable, Identifiable, Sendable {
    var id: Int { rawValue }
    case SideJITServer = 0
    case StikJIT = 1
    case JITStreamerEBLegacy = 2
    case StikJITLC = 3
    case SideStore = 4
    case StosDebug = 5
    case StosDebugLC = 6
    case builtIn = 7

    static var defaultEnabler: JITEnablerType { .builtIn }

    static var externalCases: [JITEnablerType] {
        allCases.filter { $0 != .builtIn }
    }

    static func resolved(from defaults: UserDefaults = LCUtils.appGroupUserDefault) -> JITEnablerType {
        guard defaults.object(forKey: "LCJITEnablerType") != nil else {
            return defaultEnabler
        }
        return JITEnablerType(rawValue: defaults.integer(forKey: "LCJITEnablerType")) ?? defaultEnabler
    }

    var displayName: String {
        switch self {
        case .builtIn: "Built-In JIT"
        case .StikJIT: "StikDebug"
        case .StikJITLC: "StikDebug (Another LiveContainer/Multitask)"
        case .StosDebug: "StosDebug"
        case .StosDebugLC: "StosDebug (Another LiveContainer/Multitask)"
        case .SideStore: "SideStore"
        case .JITStreamerEBLegacy: "JitStreamer-EB (Relaunch)"
        case .SideJITServer: "SideJITServer/JITStreamer 2.0"
        }
    }
}

struct LCSettingsView: View {
    @State var errorShow = false
    @State var errorInfo = ""
    @State var successShow = false
    @State var successInfo = ""

    @State private var certificateDataFound: Bool
    @State private var certImportConfirmMessage = "lc.settings.importCertificateDesc".loc
    @State private var isSelfSignerHubPresented = false

    @StateObject private var certificateImportAlert = YesNoHelper()
    @StateObject private var certificateImportFromBuiltInSideStoreAlert = YesNoHelper()
    @StateObject private var certificateRemoveAlert = YesNoHelper()
    @StateObject private var nukeSideStoreAlert = YesNoHelper()
    @StateObject private var certificateImportFileAlert = AlertHelper<URL>()
    @StateObject private var certificateImportPasswordAlert = InputHelper()

    @AppStorage("LCFrameShortcutIcons") var frameShortIcon = false
    @AppStorage("LCSwitchAppWithoutAsking") var silentSwitchApp = false
    @AppStorage("LCOpenWebPageWithoutAsking") var silentOpenWebPage = false
    @AppStorage("LCDontSignApp", store: LCUtils.appGroupUserDefault) var dontSignApp = false
    @AppStorage("LCEditBeforeInstall", store: LCUtils.appGroupUserDefault) var editBeforeInstall = false
    @AppStorage("LCStrictHiding", store: LCUtils.appGroupUserDefault) var strictHiding = false
    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) var dynamicColors = true
    @AppStorage("darkModeIcon", store: LCUtils.appGroupUserDefault) var darkModeIcon = false

    @AppStorage("LCSideJITServerAddress", store: LCUtils.appGroupUserDefault) var sideJITServerAddress : String = ""
    @AppStorage("LCDeviceUDID", store: LCUtils.appGroupUserDefault) var deviceUDID: String = ""
    @AppStorage("LCJITEnablerType", store: LCUtils.appGroupUserDefault) var JITEnabler: JITEnablerType = .defaultEnabler

    @State var store : Store

    @AppStorage("LCLoadModulesToSelf") var injectToLCItelf = false
    @AppStorage("LCIgnoreJITOnLaunch") var ignoreJITOnLaunch = false
    @AppStorage("LCSelected32BitEmulator", store: LCUtils.appGroupUserDefault) var selected32BitEmulator : String = ""
    @AppStorage("LCKeepSelectedWhenQuit") var keepSelectedWhenQuit = false
    @AppStorage("LCWaitForDebugger") var waitForDebugger = false
    @AppStorage("LCSharePrivateDataWithLiveProcess") var sharePrivateDataWithLiveProcess = false
    @AppStorage("LCArchiveCompressionLevel", store: LCUtils.appGroupUserDefault) var archiveCompressionLevel = 6
    @AppStorage("BKNoWatchdogs") var disableLiveProcessWatchdog = false

    @EnvironmentObject private var sharedModel : SharedModel
    @ObservedObject private var presetStore = LCProfilePresetStore.shared
    private let signerManager = LCSelfSignerManager.shared

    @State private var isViewAppeared = false
    @State private var helpPresent = false
    @State private var isSyncingCertFromSelfSigner = false
    @State private var showExternalJITEnablers = false
    @State private var lastExternalJITEnabler: JITEnablerType = .StikJIT

    private var builtInJITBinding: Binding<Bool> {
        Binding(
            get: { JITEnabler == .builtIn },
            set: { useBuiltIn in
                if useBuiltIn {
                    JITEnabler = .builtIn
                } else {
                    JITEnabler = lastExternalJITEnabler
                    showExternalJITEnablers = true
                }
            }
        )
    }

    private var externalJITEnablerBinding: Binding<JITEnablerType> {
        Binding(
            get: { JITEnabler == .builtIn ? lastExternalJITEnabler : JITEnabler },
            set: { newValue in
                lastExternalJITEnabler = newValue
                JITEnabler = newValue
            }
        )
    }

    @ViewBuilder
    private func settingsWarningBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption)
                .padding(.top, 2)
            Text(message)
                .font(.caption)
                .foregroundStyle(.orange)
        }
        .padding(.vertical, 2)
    }

    let storeName = LCUtils.getStoreName()

    private var defaultProfileBadgeText: String {
        switch presetStore.globalDefaultMode {
        case .off: return "Off"
        case .randomCoherentPhone: return "Auto-Random"
        case .preset: return presetStore.selectedDefaultPreset?.name ?? "Preset"
        }
    }

    @ViewBuilder
    private var defaultProfileSection: some View {
        Section {
            NavigationLink {
                LCDefaultProfileSettingsView()
            } label: {
                HStack {
                    Text("Default Container Profile")
                    Spacer()
                    Text(defaultProfileBadgeText)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } header: {
            Text("Privacy & Device Presets")
        } footer: {
            Text("Automatically apply a hardware preset or coherent randomized identity whenever new app containers are created.")
        }
    }

    private var selfSignerResultBannerBinding: Binding<LCResultBannerPayload?> {
        Binding(
            get: {
                guard sharedModel.multiLCStatus != 2,
                      sharedModel.selectedTab == .settings,
                      !isSelfSignerHubPresented,
                      !signerManager.isHubPresented else {
                    return nil
                }
                return signerManager.activeResultBanner
            },
            set: { newValue in
                signerManager.activeResultBanner = newValue
            }
        )
    }

    init() {
        _certificateDataFound = State(initialValue: LCUtils.certificateData() != nil && LCSharedUtils.certificatePassword() != nil)
        _store = State(initialValue: LCUtils.store())
    }

    var body: some View {
        NavigationStack {
            Form {
                if sharedModel.multiLCStatus != 2 {
                    LCSelfSignerSettingsSection(
                        isHubSheetPresented: $isSelfSignerHubPresented,
                        onError: { message in
                            errorInfo = message
                            errorShow = true
                        }
                    )

                    Section {
                        if signerManager.activeAccount != nil {
                            Button {
                                Task { await syncCertificateFromSelfSigner() }
                            } label: {
                                HStack(spacing: 8) {
                                    if isSyncingCertFromSelfSigner || signerManager.isBusy {
                                        ProgressView()
                                            .controlSize(.small)
                                    }
                                    Text(certificateDataFound
                                         ? "Refresh Certificate (Self-Signer)"
                                         : "Sync Certificate (Self-Signer)")
                                }
                            }
                            .disabled(isSyncingCertFromSelfSigner || signerManager.isBusy)
                        }
                        if store == .AltStore || store == .SideStore {
                            Button {
                                Task { await importCertificateFromSideStore() }
                            } label: {
                                if certificateDataFound {
                                    Text("lc.settings.refreshCertificateFromStore %@".localizeWithFormat(storeName))
                                } else {
                                    Text("lc.settings.importCertificateFromStore %@".localizeWithFormat(storeName))
                                }
                            }
                        }
                        // Shown whenever no certificate is installed, even if an
                        // Apple account is still signed in. The old menu hid this
                        // behind the account, so removing the certificate did
                        // nothing until you signed out. It stays hidden while a
                        // certificate is installed; Remove is the way to clear it.
                        if !certificateDataFound {
                            Button {
                                Task { await importCertificate() }
                            } label: {
                                Text("lc.settings.importCertificate".loc)
                            }
                        }

                        if certificateDataFound {
                            Button(role: .destructive) {
                                Task { await removeCertificate() }
                            } label: {
                                Text("lc.settings.removeCertificate".loc)
                            }
                        }

                        NavigationLink {
                            LCJITLessDiagnoseView()
                        } label: {
                            Text("lc.settings.jitlessDiagnose".loc)
                        }

                    } header: {
                        Text("JIT-less Certificate")
                    } footer: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("lc.settings.jitLessDesc".loc)
                            Text("A Development certificate/profile (get-task-allow=true) is required for JIT-less mode. Paid Developer accounts remove Apple's free 3-app / 7-day limits. For full 128-container keychain separation, the signing profile must also authorize all 129 keychain access groups from entitlements.xml (or a wildcard team group); see JIT-less Diagnose for details.")
                        }
                    }
                }
                if (store != .Unknown && store != .ADP) || LCUtils.isAppGroupAltStoreLike() {
                    Section{
                        NavigationLink {
                            LCMultiLCManagementView()
                        } label: {
                            if sharedModel.multiLCStatus == 0 {
                                Text("lc.settings.multiLC".loc)
                            } else if sharedModel.multiLCStatus == 2 {
                                Text("lc.settings.multiLCIsSecond".loc)
                            }

                        }
                        .disabled(sharedModel.multiLCStatus == 2)

                        if(sharedModel.multiLCStatus == 2) {
                            NavigationLink {
                                LCJITLessDiagnoseView()
                            } label: {
                                Text("lc.settings.jitlessDiagnose".loc)
                            }
                        }
                    } footer: {
                        Text("lc.settings.multiLCDesc".loc)
                    }
                }

                Section {
                    NavigationLink {
                        LCMultitaskSettingView()
                    } label: {
                        Text("lc.appBanner.multitask".loc)
                    }
                } footer: {
                    Text("lc.settings.multitaskDesc".loc)
                }

                defaultProfileSection

                Section {
                    Toggle(isOn: builtInJITBinding) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Built-In JIT")
                            Text("Enables JIT directly on-device over the Loopback tunnel — no external JIT app needed.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if sharedModel.multiLCStatus != 2 {
                        NavigationLink {
                            LCSelfSignerJITLauncherView()
                        } label: {
                            Label("JIT Debugger", systemImage: "bolt.circle.fill")
                        }
                    }

                    DisclosureGroup(isExpanded: $showExternalJITEnablers) {
                        Picker(selection: externalJITEnablerBinding) {
                            ForEach(JITEnablerType.externalCases) { enablerType in
                                Text(enablerType.displayName).tag(enablerType)
                            }
                        } label: {
                            Text("lc.settings.jitEnabler".loc)
                        }

                        if JITEnabler == .SideJITServer || JITEnabler == .JITStreamerEBLegacy {
                            HStack {
                                Text("lc.settings.JitAddress".loc)
                                Spacer()
                                TextField(JITEnabler == .SideJITServer ? "http://x.x.x.x:8080" : "http://[fd00::]:9172", text: $sideJITServerAddress)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                        if JITEnabler == .SideJITServer {
                            HStack {
                                Text("lc.settings.JitUDID".loc)
                                Spacer()
                                TextField("", text: $deviceUDID)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                    } label: {
                        HStack {
                            Text("External / Advanced")
                            Spacer()
                            if JITEnabler != .builtIn {
                                Text(JITEnabler.displayName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                } header: {
                    Text("JIT")
                } footer: {
                    if JITEnabler == .builtIn {
                        Text("Built-In JIT uses your paired Loopback tunnel to attach JIT to LiveContainer and sideloaded device apps automatically.")
                    } else {
                        Text("lc.settings.JitDesc".loc)
                    }
                }

                Section {
                    Toggle(isOn: $dynamicColors) {
                        Text("lc.settings.dynamicColors".loc)
                    }
                    Toggle(isOn: $darkModeIcon) {
                        Text("lc.settings.darkModeIcon".loc)
                    }
                    Toggle(isOn: $frameShortIcon) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("lc.settings.FrameIcon".loc)
                            Text("lc.settings.FrameIconDesc".loc)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("lc.settings.interface".loc)
                } footer: {
                    Text("lc.settings.dynamicColors.desc".loc)
                }

                Section {
                    Toggle(isOn: $dontSignApp) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("lc.settings.dontSign".loc)
                            Text("lc.settings.dontSignDesc".loc)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if dontSignApp {
                        settingsWarningBanner("On iOS 26+, unsigned apps cannot launch JIT-less and require JIT on every launch.")
                    }
                    Toggle(isOn: $editBeforeInstall) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("lc.settings.editBeforeInstall".loc)
                            Text("lc.settings.editBeforeInstallDesc".loc)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Signing & Installation")
                }

                Section {
                    Toggle(isOn: $silentSwitchApp) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("lc.settings.silentSwitchApp".loc)
                            Text("lc.settings.silentSwitchAppDesc".loc)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $silentOpenWebPage) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("lc.settings.silentOpenWebPage".loc)
                            Text("lc.settings.silentOpenWebPageDesc".loc)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Picker(selection: $selected32BitEmulator) {
                        Text("lc.common.none".loc).tag("")
                        ForEach(sharedModel.arm32EmuApps, id: \.self) { app in
                            Text(app.appInfo.displayName()).tag(app.appInfo.relativeBundlePath ?? "")
                        }
                    } label: {
                        Text("lc.settings.selected32BitEmulator".loc)
                    }
                    if sharedModel.isHiddenAppUnlocked {
                        Toggle(isOn: $strictHiding) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("lc.settings.strictHiding".loc)
                                Text("lc.settings.strictHidingDesc".loc)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .onChange(of: strictHiding) { _, _ in
                            LCLaunchCatalogSync.syncFromSharedModel()
                        }
                    }
                } header: {
                    Text("Launch Behavior")
                }

                Section {
                    let level = Binding<Double>(
                        get: { Double(archiveCompressionLevel) },
                        set: { archiveCompressionLevel = Int($0.rounded()) }
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("lc.settings.archiveCompression".loc)
                            Spacer()
                            Text("\(Int(level.wrappedValue.rounded()))")
                                .font(.body.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText())
                                .accessibilityHidden(true)
                        }
                        Text("lc.settings.archiveCompression.desc".loc)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: level, in: 0...9, step: 1) {
                        Text("lc.settings.archiveCompression".loc)
                    }
                    .accessibilityValue("\(Int(level.wrappedValue.rounded()))")
                    if sharedModel.multiLCStatus != 2 {
                        NavigationLink {
                            LCStorageManagementView()
                        } label: {
                            Text("lc.settings.storageManagement".loc)
                        }
                    }
                    NavigationLink {
                        LCDataManagementView()
                    } label: {
                        Text("lc.settings.dataManagement".loc)
                    }
                    Button {
                        clearNotifications()
                    } label: {
                        Text("lc.settings.clearNotifications".loc)
                    }
                } header: {
                    Text("Storage & Data")
                }

                Section {
                    Button {
                        helpPresent = true
                    } label: {
                        Label("Help & Documentation", systemImage: "questionmark.circle")
                    }
                    HStack {
                        Image("GitHub")
                        Button("LiveContainer/LiveContainer") {
                            openGitHub()
                        }
                    }
                    HStack {
                        Image("Twitter")
                        Button("khanhduytran0") {
                            openTwitter()
                        }
                    }
                    HStack {
                        Image("GitHub")
                        Button("Huge_Black") {
                            openGitHub2()
                        }
                    }
                } header: {
                    Text("lc.settings.about".loc)
                } footer: {
                    Text("lc.settings.warning".loc)
                }

                VStack{
                    Text(LCUtils.getVersionInfo())
                        .foregroundStyle(.gray)
                        .onTapGesture(count: 5) {
                            sharedModel.developerMode = true
                        }
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .background { Color(UIColor.systemGroupedBackground) }
                    .listRowInsets(EdgeInsets())

                if sharedModel.developerMode {
                    Section {
                        Toggle(isOn: $injectToLCItelf) {
                            Text("lc.settings.injectLCItself".loc)
                        }
                        Toggle(isOn: $ignoreJITOnLaunch) {
                            Text("Ignore JIT on Launching App")
                        }
                        if ignoreJITOnLaunch {
                            settingsWarningBanner("Skipping JIT on launch breaks 32-bit apps and unsigned binaries that require JIT.")
                        }
                        Toggle(isOn: $keepSelectedWhenQuit) {
                            Text("Keep Selected App when Quit")
                        }
                        Toggle(isOn: $waitForDebugger) {
                            Text("Wait For Debugger")
                        }
                        if waitForDebugger {
                            settingsWarningBanner("Pauses app startup for up to 100s waiting for a debugger. iOS watchdog may terminate the app if no debugger attaches.")
                        }
                        Toggle(isOn: $sharePrivateDataWithLiveProcess) {
                            Text("Allow Private Data access from LiveProcess")
                        }
                        Toggle(isOn: $disableLiveProcessWatchdog) {
                            Text("Disable LiveProcess watchdog termination")
                        }
                        Button {
                            export()
                        } label: {
                            Text("Export Cert")
                        }
                        Button {
                            exportDyld()
                        } label: {
                            Text("Export Dyld")
                        }
                        if UserDefaults.sideStoreExist() {
                            Button {
                                Task { await nukeSideStore() }
                            } label: {
                                Text("Nuke SideStore")
                            }
                        }
                        Button {
                            exportMainBundle()
                        } label: {
                            Text("Export Main Bundle")
                        }
                        Button {
                            resetSymbolOffsets()
                        } label: {
                            Text("Reset Symbol Offsets")
                        }
                        if isHostRuntimeInspectorAvailable {
                            Button {
                                presentRuntimeInspectorOverlay()
                            } label: {
                                Text("Show Runtime Inspector Overlay")
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Runtime Inspector Overlay")
                                Text("Runs inside guest apps. Long-press an app and choose \"Launch in Debug Studio\".")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        Text("Developer Settings")
                    } footer: {
                        Text("lc.settings.injectLCItselfDesc".loc)
                    }
                }
            }
            .navigationTitle("lc.tabView.settings".loc)
            .alert("lc.common.error".loc, isPresented: $errorShow){
            } message: {
                Text(errorInfo)
            }
            .alert("lc.common.success".loc, isPresented: $successShow){
            } message: {
                Text(successInfo)
            }
            .alert("lc.settings.importCertificate".loc, isPresented: $certificateImportAlert.show) {
                Button {
                    certificateImportAlert.close(result: true)
                } label: {
                    Text("lc.common.ok".loc)
                }

                Button("lc.common.cancel".loc, role: .cancel) {
                    certificateImportAlert.close(result: false)
                }
            } message: {
                Text(certImportConfirmMessage)
            }
            .alert("lc.settings.removeCertificate".loc, isPresented: $certificateRemoveAlert.show) {
                Button(role: .destructive) {
                    certificateRemoveAlert.close(result: true)
                } label: {
                    Text("lc.common.ok".loc)
                }

                Button("lc.common.cancel".loc, role: .cancel) {
                    certificateRemoveAlert.close(result: false)
                }
            } message: {
                Text("lc.settings.removeCertificateDesc".loc)
            }
            .alert("Nuke Built-in SideStore?", isPresented: $nukeSideStoreAlert.show) {
                Button(role: .destructive) {
                    nukeSideStoreAlert.close(result: true)
                } label: {
                    Text("lc.common.delete".loc)
                }

                Button("lc.common.cancel".loc, role: .cancel) {
                    nukeSideStoreAlert.close(result: false)
                }
            } message: {
                Text("This permanently deletes the Built-in SideStore database and installed SideStore app files from the App Group container. This action cannot be undone.")
            }
            .alert("lc.settings.importCertFromBuiltinSideStore".loc, isPresented: $certificateImportFromBuiltInSideStoreAlert.show) {
                Button {
                    certificateImportFromBuiltInSideStoreAlert.close(result: true)
                } label: {
                    Text("lc.common.ok".loc)
                }
                Button("lc.common.cancel".loc, role: .cancel) {
                    certificateImportFromBuiltInSideStoreAlert.close(result: false)
                }
            } message: {
                Text("lc.settings.importCertFromBuiltinSideStoreDesc".loc)
            }
            .betterFileImporter(isPresented: $certificateImportFileAlert.show,
                                types: [UTType(filenameExtension: "p12"), UTType(filenameExtension: "pfx")].compactMap { $0 },
                                multiple: false, callback: { fileUrls in
                certificateImportFileAlert.close(result: fileUrls.first)
            }, onDismiss: {
                certificateImportFileAlert.close(result: nil)
            })
            .textFieldAlert(
                isPresented: $certificateImportPasswordAlert.show,
                title: "lc.settings.importCertificateInputPassword".loc,
                text: $certificateImportPasswordAlert.initVal,
                placeholder: "",
                action: { newText in
                    certificateImportPasswordAlert.close(result: newText)
                },
                actionCancel: {_ in
                    certificateImportPasswordAlert.close(result: nil)
                    certificateImportPasswordAlert.show = false
                }
            )
            .sheet(isPresented: $helpPresent) {
                LCHelpView(isPresent: $helpPresent)
            }
            .sheet(isPresented: $isSelfSignerHubPresented) {
                LCSelfSignerHubView()
            }
        }
        .lcResultToast(payload: selfSignerResultBannerBinding)
        .onAppear() {
            refreshCertificateDataFound()
            if JITEnabler != .builtIn {
                lastExternalJITEnabler = JITEnabler
                showExternalJITEnablers = true
            }
            if !isViewAppeared {
                guard sharedModel.selectedTab == .settings, let link = sharedModel.deepLink else { return }
                sharedModel.deepLink = nil
                handleURL(url: link)
                isViewAppeared = true
            }
        }
        .onChange(of: signerManager.activeAccount?.activeCertificateSerial) { _, _ in
            refreshCertificateDataFound()
        }
        .onChange(of: signerManager.hostCertificateSummary.present) { _, _ in
            refreshCertificateDataFound()
        }
        .onChange(of: sharedModel.deepLink) { _, link in
            guard sharedModel.selectedTab == .settings, let link else { return }
            sharedModel.deepLink = nil
            handleURL(url: link)
        }
    }

    private func refreshCertificateDataFound() {
        certificateDataFound = LCUtils.certificateData() != nil && LCSharedUtils.certificatePassword() != nil
    }

    func openGitHub() {
        UIApplication.shared.open(URL(string: "https://github.com/LiveContainer/LiveContainer")!)
    }

    func openGitHub2() {
        UIApplication.shared.open(URL(string: "https://github.com/hugeBlack")!)
    }

    func openTwitter() {
        UIApplication.shared.open(URL(string: "https://twitter.com/khanhduytran0")!)
    }

    func clearNotifications() {
        let notificationCenter = UNUserNotificationCenter.current()
        notificationCenter.removeAllDeliveredNotifications()
        notificationCenter.removeAllPendingNotificationRequests()
        notificationCenter.setBadgeCount(0)
    }

    func export() {
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!

        // 1. Copy embedded.mobileprovision from the main bundle to Documents
        if let embeddedURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            let destinationURL = documentsURL.appendingPathComponent("embedded.mobileprovision")
            do {
                try fileManager.copyItem(at: embeddedURL, to: destinationURL)
                print("Successfully copied embedded.mobileprovision to Documents.")
            } catch {
                print("Error copying embedded.mobileprovision: \(error)")
            }
        } else {
            print("embedded.mobileprovision not found in the main bundle.")
        }

        // 2. Read "certData" from UserDefaults and save to cert.p12 in Documents
        if let certData = LCUtils.certificateData() {
            let certFileURL = documentsURL.appendingPathComponent("cert.p12")
            do {
                try certData.write(to: certFileURL)
                print("Successfully wrote certData to cert.p12 in Documents.")
            } catch {
                print("Error writing certData to cert.p12: \(error)")
            }
        } else {
            print("certData not found in UserDefaults.")
        }

        // 3. Read "certPassword" from UserDefaults and save to pass.txt in Documents
        if let certPassword = LCSharedUtils.certificatePassword() {
            let passwordFileURL = documentsURL.appendingPathComponent("pass.txt")
            do {
                try certPassword.write(to: passwordFileURL, atomically: true, encoding: .utf8)
                print("Successfully wrote certPassword to pass.txt in Documents.")
            } catch {
                print("Error writing certPassword to pass.txt: \(error)")
            }
        } else {
            print("certPassword not found in UserDefaults.")
        }
    }

    func exportMainBundle() {
        let url = Bundle.main.bundleURL
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let destinationURL = documentsURL.appendingPathComponent(url.lastPathComponent)
            try fileManager.copyItem(at: url, to: destinationURL)
            print("Successfully copied main bundle to Documents.")
        } catch {
            print("Error copying main bundle \(error)")
        }
    }

    func resetSymbolOffsets() {
        LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
    }

    private var isHostRuntimeInspectorAvailable: Bool {
        let sharedSel = NSSelectorFromString("shared")
        let overlaySel = NSSelectorFromString("overlayWindow")
        let tapSel = NSSelectorFromString("handleOverlayPillTap")
        guard let serverCls = NSClassFromString("LCDebugServer") as? NSObject.Type,
              serverCls.responds(to: sharedSel),
              let shared = serverCls.perform(sharedSel)?.takeUnretainedValue() as? NSObject else {
            return false
        }
        return shared.responds(to: tapSel) &&
            shared.responds(to: overlaySel) &&
            shared.perform(overlaySel)?.takeUnretainedValue() != nil
    }

    func presentRuntimeInspectorOverlay() {
        let sharedSel = NSSelectorFromString("shared")
        if let serverCls = NSClassFromString("LCDebugServer") as? NSObject.Type,
           serverCls.responds(to: sharedSel),
           let shared = serverCls.perform(sharedSel)?.takeUnretainedValue() as? NSObject {
            let sel = NSSelectorFromString("handleOverlayPillTap")
            if shared.responds(to: sel) {
                shared.perform(sel)
            }
        }
    }

    func syncCertificateFromSelfSigner() async {
        guard !isSyncingCertFromSelfSigner else { return }
        isSyncingCertFromSelfSigner = true
        defer { isSyncingCertFromSelfSigner = false }

        do {
            let message = try await signerManager.syncJITLessCertificateNow(forceRegenerate: false)
            refreshCertificateDataFound()
            signerManager.activeResultBanner = LCResultBannerPayload(
                style: .success,
                title: "Certificate Synced",
                detail: message,
                autoDismissAfter: .seconds(4.5)
            )
        } catch {
            refreshCertificateDataFound()
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func importCertificate() async {
        guard let certificateURL = await certificateImportFileAlert.open() else {
            return
        }
        let scoped = certificateURL.startAccessingSecurityScopedResource()
        defer { if scoped { certificateURL.stopAccessingSecurityScopedResource() } }
        guard let certificatePassword = await certificateImportPasswordAlert.open() else {
            return
        }
        let certificateData: Data
        do {
            certificateData = try Data(contentsOf: certificateURL)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }

        let preview = LCCertificateDiagnostics.preview(p12Data: certificateData, password: certificatePassword)
        guard preview.isValid else {
            errorInfo = preview.errorMessage ?? "lc.settings.invalidCertError".loc
            errorShow = true
            return
        }
        // A valid p12 with the right password is enough, which is all
        // SideInstaller checks. The team is shown in the confirmation below
        // rather than used to refuse the file: when another tool signed
        // LiveContainer, its team is that tool's, and rejecting on it blocks
        // the certificate the user actually wants.

        let dateText = preview.expiresAt.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? "unknown"
        let replacing = LCSelfSignerCertificateBridge.currentHostCertificateFingerprint() != nil
        let keychainNote = LCCertificateDiagnostics.inspectInstalledApp().keychainSeparationReady
            ? "129/129 keychain groups present."
            : "Keychain separation is off (the installed profile lacks some of the 129 groups); guest apps still work."
        certImportConfirmMessage = """
        \(preview.commonName) (\(preview.kind.rawValue))
        Team: \(preview.teamID ?? "unknown") · Expires: \(dateText)
        \(replacing ? "This replaces the current signing certificate; guest apps will re-sign on next launch." : "Import this certificate for JIT-less guest app signing?")
        \(keychainNote)
        """
        guard let doImport = await certificateImportAlert.open(), doImport else {
            return
        }

        LCSharedUtils.saveCertificateData(certificateData, password: certificatePassword)
        certificateDataFound = true
        UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")
    }

    func importCertificateFromSideStore() async {
        if UserDefaults.sideStoreExist() {
            if let ans = await certificateImportFromBuiltInSideStoreAlert.open(), ans {
                guard let cert = LCSharedFormatters.readBuiltInSideStoreCertificate() else {
                    errorInfo = "lc.settings.importCertFromBuiltinSideStore.certNotFounndErr".loc
                    errorShow = true
                    return
                }

                onSideStoreCertificateCallback(certificateData: cert.certData, password: cert.password)

                return
            }
        }

        let storeScheme : String
        if store == .AltStore {
            storeScheme = "altstore-classic"
        } else {
            storeScheme = "sidestore"
        }

        guard let url = URL(string: "\(storeScheme.lowercased())://certificate?callback_template=livecontainer%3A%2F%2Fcertificate%3Fcert%3D%24%28BASE64_CERT%29%26password%3D%24%28PASSWORD%29") else {
            errorInfo = "Failed to initialize certificate import URL."
            errorShow = true
            return
        }
        await UIApplication.shared.open(url)
    }
    func onSideStoreCertificateCallback(certificateData: Data, password: String) {
        LCSharedUtils.saveCertificateData(certificateData, password: password)
        certificateDataFound = true
    }

    func removeCertificate() async {
        guard let doRemove = await certificateRemoveAlert.open(), doRemove else {
            return
        }

        LCSharedUtils.clearCertificateData()
        certificateDataFound = false
        // Otherwise Self-Signer's auto-sync re-pushes the Portal p12 on the next
        // launch/foreground, immediately undoing the removal.
        signerManager.updateSettings { $0.autoSyncJITLessCertificate = false }
        UserDefaults.standard.set(nil, forKey: "LCAppGroupID")
    }

    func nukeSideStore() async {
        guard let doRemove = await nukeSideStoreAlert.open(), doRemove else {
            return
        }
        do {
            let fm = FileManager.default
            let sidestoreAppGroupURL = LCPath.lcGroupDocPath.deletingLastPathComponent()
            let databaseURL = sidestoreAppGroupURL.appendingPathComponent("Database")
            let appsURL = sidestoreAppGroupURL.appendingPathComponent("Apps")
            if fm.fileExists(atPath: databaseURL.path) {
                try fm.removeItem(at: databaseURL)
            }
            if fm.fileExists(atPath: appsURL.path) {
                try fm.removeItem(at: appsURL)
            }
            LCAppStorageSizeStore.shared.invalidateAllData()
            successInfo = "Built-in SideStore database and apps were removed."
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func exportDyld() {
        let url = URL(fileURLWithPath: "/usr/lib/dyld")
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let destinationURL = documentsURL.appendingPathComponent(url.lastPathComponent)
            try fileManager.copyItem(at: url, to: destinationURL)
            print("Successfully copied dyld to Documents.")
        } catch {
            print("Error copying dyld \(error)")
        }
    }

    func handleURL(url: URL) {
        if url.host == "certificate" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
                guard let encodedCert = queryItems["cert"]?.removingPercentEncoding,
                      let password = queryItems["password"],
                      let certData = Data(base64Encoded: encodedCert)
                else { return }

                onSideStoreCertificateCallback(certificateData: certData, password: password)

            }
        }
    }
}

private struct LCSelfSignerSettingsSection: View {
    private let signerManager = LCSelfSignerManager.shared
    @ObservedObject private var autoRefresh = LCSelfSignerAutoRefreshScheduler.shared
    @Binding var isHubSheetPresented: Bool
    let onError: (String) -> Void

    @State private var isRefreshingSelf = false

    var body: some View {
        Section {
            Button {
                signerManager.activeHubSection = .overview
                isHubSheetPresented = true
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.title2)
                        .foregroundStyle(healthColor)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(signerManager.activeAccount?.appleID ?? "Set Up Apple Account")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(statusSubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
            }
            .foregroundStyle(.primary)

            Button {
                Task { await performRefreshSelf() }
            } label: {
                HStack(spacing: 8) {
                    if isRefreshingSelf || signerManager.isBusy {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "arrow.triangle.2.circlepath")
                    }
                    Text(isRefreshingSelf ? "Refreshing LiveContainer…" : "Refresh LiveContainer Now")
                }
                .frame(minHeight: 36)
            }
            .disabled(isRefreshingSelf || signerManager.isBusy || signerManager.activeAccount == nil)

            Toggle("Auto-Sync JIT-less Certificate", isOn: autoSyncBinding)

            Toggle("lc.settings.signInAsXcode".loc, isOn: Binding(
                get: { signerManager.settings.presentAsXcodeIdentity },
                set: { newValue in
                    signerManager.updateSettings { $0.presentAsXcodeIdentity = newValue }
                    LCPortal.shared.customHeaders.grandSlam.presentAsXcode = newValue
                }
            ))

            Toggle("7-Day Expiry Reminders", isOn: remindersBinding)

            Toggle("Scheduled Self-Refresh", isOn: Binding(
                get: { autoRefresh.enabled },
                set: { autoRefresh.enabled = $0 }
            ))
            if autoRefresh.enabled {
                Picker("Refresh Interval", selection: Binding(
                    get: { autoRefresh.intervalHours },
                    set: { autoRefresh.intervalHours = $0 }
                )) {
                    Text("Every 6 hours").tag(6)
                    Text("Every 12 hours").tag(12)
                    Text("Every 24 hours").tag(24)
                }
                if let last = autoRefresh.lastRunAt {
                    Text("Last automatic refresh: \(last.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if autoRefresh.needsManualConfirmation {
                    Text("Automatic refresh is paused until a manual refresh succeeds.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if let error = autoRefresh.lastError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                    Button("Copy Refresh Diagnostics") {
                        UIPasteboard.general.string = error
                    }
                }
            }

            Picker("Anisette Mode", selection: anisetteBinding) {
                ForEach(LCAnisetteStrategy.allCases) { strategy in
                    Text(strategy.displayName).tag(strategy)
                }
            }
        } header: {
            Text("Account & Self-Signing")
        } footer: {
            Text("Sign in once to self-refresh LiveContainer, automatically sync your JIT-less signing certificate, and sideload IPAs directly on-device.")
        }
    }

    private var healthColor: Color {
        switch signerManager.health {
        case .ready: return .green
        case .attention: return .orange
        case .expiredOrError: return .red
        case .unconfigured: return .secondary
        }
    }

    private var statusSubtitle: String {
        if let account = signerManager.activeAccount {
            let teamSummary = account.selectedTeam?.kind.displayName ?? "Apple Developer"
            return signerManager.hostCertificateSummary.present
                ? "\(teamSummary) • Cert Synced"
                : "\(teamSummary) • Tap to Sync Cert"
        }
        return "Open Account & Self-Signer Hub"
    }

    private var autoSyncBinding: Binding<Bool> {
        Binding(
            get: { signerManager.settings.autoSyncJITLessCertificate },
            set: { newValue in
                signerManager.updateSettings { $0.autoSyncJITLessCertificate = newValue }
            }
        )
    }

    private var remindersBinding: Binding<Bool> {
        Binding(
            get: { signerManager.settings.autoRefreshRemindersEnabled },
            set: { newValue in
                signerManager.updateSettings { $0.autoRefreshRemindersEnabled = newValue }
            }
        )
    }

    private var anisetteBinding: Binding<LCAnisetteStrategy> {
        Binding(
            get: { signerManager.settings.anisetteStrategy },
            set: { newValue in
                signerManager.updateSettings { $0.anisetteStrategy = newValue }
            }
        )
    }

    private func performRefreshSelf() async {
        guard !isRefreshingSelf else { return }
        isRefreshingSelf = true
        defer { isRefreshingSelf = false }
        do {
            let summary = try await signerManager.refreshSelf()
            if summary.failedItems.isEmpty {
                LCSelfSignerAutoRefreshScheduler.shared.noteManualRefreshSucceeded()
            }
        } catch {
            if signerManager.activeResultBanner?.style != .failure {
                onError(error.localizedDescription)
            }
        }
    }
}
