//
//  LCAppSettingsView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/9/16.
//

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LCAppSettingsView: View {
    private let documentPickerCoordinator = DocumentPickerCoordinator()
    @Environment(\.dismiss) private var dismiss

    @MainActor
    private final class DocumentPickerCoordinator: NSObject, UIDocumentPickerDelegate {
        var onDocumentPicked: (@MainActor (URL) -> Void)?

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onDocumentPicked?(url)
        }
    }
    
    private var appInfo : LCAppInfo
    
    @ObservedObject private var model : LCAppModel
    

    @StateObject private var renameFolderInput = InputHelper()
    @StateObject private var moveToAppGroupAlert = YesNoHelper()
    @StateObject private var moveToPrivateDocAlert = YesNoHelper()
    @StateObject private var signUnsignedAlert = YesNoHelper()
    @StateObject private var addExternalNonLocalContainerWarningAlert = YesNoHelper()
    @State var choosingStorage = false
    
    @State private var errorShow = false
    @State private var errorInfo = ""
    @State private var successShow = false
    @State private var successInfo = ""
    @State private var selectUnusedContainerSheetShow = false
    
    @State private var appOriginalSizeBytes: Int64?
    @State private var appDataSizeBytes: Int64?
    @State private var appTotalSizeBytes: Int64?
    @State private var reclaimableCacheBytes: Int64?
    @State private var isStorageLoading = false
    @State private var isClearingCacheAndTemp = false

    @AppStorage("LCLaunchInMultitaskMode") private var globalLaunchInMultitaskMode = false
    @AppStorage("LCIgnoreJITOnLaunch") private var globalIgnoreJITOnLaunch = false

    private enum ModeSwitchConfirmation: Identifiable {
        case toClassicMode
        case toMultitaskMode

        var id: Int {
            switch self {
            case .toClassicMode: 0
            case .toMultitaskMode: 1
            }
        }
    }

    private enum StealthConflictAction: Identifiable {
        case enableGlobalExport
        case enableHideLiveContainer

        var id: Int {
            switch self {
            case .enableGlobalExport: 0
            case .enableHideLiveContainer: 1
            }
        }
    }

    @State private var pendingModeSwitch: ModeSwitchConfirmation?
    @State private var pendingStealthConflict: StealthConflictAction?

    @EnvironmentObject private var sharedModel : SharedModel

    private var isAppOrContainerRunning: Bool {
        if model.isAppRunning || sharedModel.activeDebugApp == model {
            return true
        }
        return model.uiContainers.contains { container in
            MultitaskManager.isUsing(container: container.folderName)
                || LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil
        }
    }

    private var isModuleLoaderDisabled: Bool {
        model.uiDontInjectModuleLoader || model.uiDontLoadModuleLoader
    }

    private var isEffectiveMultitaskActive: Bool {
        guard !model.uiClassicMode && !model.uiIs32bit else { return false }
        return model.uiIsMultitaskModeSpecificed == .yes
            || (model.uiIsMultitaskModeSpecificed == .default && globalLaunchInMultitaskMode)
    }

    private var exportModuleSymbolsGloballyBinding: Binding<Bool> {
        Binding(
            get: { model.uiExportModuleSymbolsGlobally },
            set: { newValue in
                if newValue && model.uiHideLiveContainer && !model.uiDontInjectModuleLoader {
                    pendingStealthConflict = .enableGlobalExport
                } else {
                    model.uiExportModuleSymbolsGlobally = newValue
                }
            }
        )
    }

    private var hideLiveContainerBinding: Binding<Bool> {
        Binding(
            get: { model.uiHideLiveContainer },
            set: { newValue in
                if newValue && model.uiExportModuleSymbolsGlobally && !model.uiDontInjectModuleLoader {
                    pendingStealthConflict = .enableHideLiveContainer
                } else {
                    model.uiHideLiveContainer = newValue
                }
            }
        )
    }
    
    init(model: LCAppModel) {
        self.appInfo = model.appInfo
        self._model = ObservedObject(wrappedValue: model)
    }
    
    var body: some View {
        Form {
            if isAppOrContainerRunning {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.subheadline)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("App Currently Running")
                                .font(.subheadline.weight(.semibold))
                            Text("Close this app in Multitask or other LiveContainer instances before re-signing, moving between Shared/Private storage, or clearing caches.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .listRowBackground(Color.orange.opacity(0.12))
                }
            }

            Section {
                let _ = model.metadataRevision
                HStack {
                    Text("App Name")
                    Spacer()
                    Text(model.displayName)
                        .foregroundStyle(.gray)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
                HStack {
                    Text("lc.appSettings.bundleId".loc)
                    Spacer()
                    Text(model.bundleIdentifier)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(.gray)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
                HStack {
                    Text("Bundle Folder")
                    Spacer()
                    Text(appInfo.relativeBundlePath)
                        .foregroundStyle(.gray)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
                LCAppSettingsVersionRow(model: model)
                NavigationLink {
                    LCAppMetadataEditorView(model: model)
                } label: {
                    HStack(spacing: 8) {
                        Label("Edit App Name, Bundle ID & Version", systemImage: "pencil.and.list.clipboard")
                        Spacer()
                        if appInfo.hasOriginalMetadataBackup() {
                            Text("Edited")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(Color.blue)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.blue.opacity(0.14), in: .capsule)
                        }
                    }
                }
                NavigationLink {
                    LCAppInfoPlistEditorView(model: model)
                } label: {
                    Label("Edit Info.plist", systemImage: "doc.badge.gearshape")
                }
                HStack {
                    Text("lc.appSettings.remark".loc)
                    Spacer()
                    TextField("lc.appSettings.remarkPlaceholder".loc, text: $model.uiRemark)
                        .foregroundStyle(.gray)
                        .multilineTextAlignment(.trailing)
                }
                if !model.uiIsShared {
                    Menu {
                        Picker("lc.appSettings.moduleFolder".loc, selection: $model.uiModuleFolder) {
                            Label("lc.common.none".loc, systemImage: "nosign").tag(Optional<String>(nil))
                            ForEach(sharedModel.moduleFolderNames, id:\.self) { folderName in
                                Text(folderName).tag(Optional(folderName))
                            }
                        }
                    } label: {
                        HStack {
                            Text("lc.appSettings.moduleFolder".loc)
                                .foregroundStyle(isModuleLoaderDisabled ? .secondary : .primary)
                            Spacer()
                            Text(model.uiModuleFolder == nil ? "lc.common.none".loc : model.uiModuleFolder!)
                                .foregroundStyle(isModuleLoaderDisabled ? .secondary : .primary)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    .disabled(isModuleLoaderDisabled)
                } else {
                    HStack {
                        Text("lc.appSettings.moduleFolder".loc)
                            .foregroundStyle(isModuleLoaderDisabled ? .secondary : .primary)
                        Spacer()
                        Text(model.uiModuleFolder == nil ? "lc.common.none".loc : model.uiModuleFolder!)
                            .foregroundStyle(.gray)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if isModuleLoaderDisabled {
                    Text("Module folder requires ModuleLoader to be enabled.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                
                if let bundlePath = appInfo.bundlePath() {
                    let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
                    NavigationLink {
                        LCBinaryInspectorView(
                            bundleURL: bundleURL,
                            title: appInfo.displayName() ?? "Binary Inspector"
                        )
                    } label: {
                        Label("Inspect App Binaries", systemImage: "cpu.fill")
                    }

                    NavigationLink {
                        LCFileExplorerView(
                            root: LCFileExplorerRoot(
                                title: appInfo.displayName() ?? "App Bundle",
                                rootURL: bundleURL,
                                isReadOnly: sharedModel.multiLCStatus == 2,
                                readOnlyReason: sharedModel.multiLCStatus == 2 ? "Secondary LiveContainer" : nil
                            )
                        )
                    } label: {
                        Label("Browse App Bundle", systemImage: "folder.fill")
                    }
                }

                if !model.uiIsShared {
                    if LCUtils.isAppGroupAltStoreLike()
                        || LCUtils.store() == .ADP
                        || (LCUtils.store() == .SelfSigner && LCSharedUtils.appGroupPath() != nil) {
                        Button("lc.appSettings.toSharedApp".loc) {
                            Task { await moveToAppGroup() }
                        }
                        .disabled(isAppOrContainerRunning)
                    }
                } else if sharedModel.multiLCStatus != 2 {
                    Button("lc.appSettings.toPrivateApp".loc) {
                        Task { await movePrivateDoc() }
                    }
                    .disabled(isAppOrContainerRunning)
                }
            } header: {
                Text("lc.common.data".loc)
            }
            
            Section {
                ForEach(model.uiContainers.indices, id:\.self) { i in
                    NavigationLink {
                        LCContainerView(container: model.uiContainers[i], uiDefaultDataFolder: $model.uiDefaultDataFolder, delegate: self)
                    } label: {
                        Text(model.uiContainers[i].name)
                    }
                }
                if(model.uiContainers.count < SharedModel.keychainAccessGroupCount) {
                    Button {
                        Task{ await createFolder() }
                    } label: {
                        Text("lc.appSettings.newDataFolder".loc)
                    }
                    Button {
                        choosingStorage = true
                    } label: {
                        Text("lc.appSettings.selectExternalStorage".loc)
                    }
                    if(!model.uiIsShared) {
                        Button {
                            selectUnusedContainerSheetShow = true
                        } label: {
                            Text("lc.container.selectUnused".loc)
                        }
                    }
                }
                
            } header: {
                Text("lc.common.container".loc)
            }
            
            
            Section {
                if globalIgnoreJITOnLaunch {
                    inlineWarningRow("Global \"Ignore JIT on Launching App\" is enabled in Developer Settings. Automatic JIT requests are skipped on launch.")
                }

                Toggle(isOn: $model.uiHelperProcessesSupport) {
                    Text("lc.appSettings.helperProcessesSupport".loc)
                }
                .disabled(model.uiIs32bit)
                Toggle(isOn: $model.uiIsJITNeeded) {
                    Text("lc.appSettings.launchWithJit".loc)
                }
                .disabled(model.uiIs32bit)
                if model.uiIsJITNeeded, !model.uiIs32bit {
                    HStack {
                        Text("lc.appSettings.jit26.script".loc)
                        Spacer()
                        if let base64String = model.jitLaunchScriptJs, !base64String.isEmpty {
                            // Show a generic name since we're not storing the filename
                            Text("lc.appSettings.jit26.scriptLoaded".loc)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.primary)

                            Button(action: {
                                model.jitLaunchScriptJs = nil
                            }) {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.gray)
                            }
                            .buttonStyle(BorderlessButtonStyle())
                        } else {
                            Text("No file selected")
                                .foregroundStyle(.gray)
                        }
                        Button(action: {
                            // This will trigger the file picker
                            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.javaScript], asCopy: true)
                            picker.allowsMultipleSelection = false
                            documentPickerCoordinator.onDocumentPicked = { url in
                                do {
                                    let data = try Data(contentsOf: url)
                                    // Store the Base64-encoded string of the file content
                                    model.jitLaunchScriptJs = data.base64EncodedString()
                                } catch {
                                    errorInfo = "Failed to read file: \(error.localizedDescription)"
                                    errorShow = true
                                }
                            }
                            picker.delegate = documentPickerCoordinator

                            UIApplication.shared.lcTopmostViewController()?.present(picker, animated: true)
                        }) {
                            Text("lc.common.select".loc)
                        }
                    }
                }
                if model.uiIs32bit {
                    if sharedModel.arm32EmuApps.isEmpty {
                        inlineWarningRow("No 32-bit emulator is installed. Install a compatible 32-bit emulator app before launching this 32-bit app.")
                    }
                    Picker(selection: $model.uiSelected32BitEmulator) {
                        Text("lc.common.default".loc).tag("")
                        ForEach(sharedModel.arm32EmuApps, id: \.self) { app in
                            Text(app.appInfo.displayName()).tag(app.appInfo.relativeBundlePath ?? "")
                        }
                    } label: {
                        Text("lc.appSettings.selected32BitEmulator".loc)
                    }
                }
            } footer: {
                if model.uiIsJITNeeded {
                    Text("lc.appSettings.launchWithJitDesc".loc + "\n" + "lc.appSettings.jit26.scriptDesc".loc)
                } else {
                    Text("lc.appSettings.launchWithJitDesc".loc)
                }
            }

            Section {
                Toggle(isOn: $model.uiIsLocked) {
                    Text("lc.appSettings.lockApp".loc)
                }
                .onChange(of: model.uiIsLocked) { _, newValue in
                    Task { await model.setLocked(newLockState: newValue) }
                }

                if model.uiIsLocked {
                    Toggle(isOn: $model.uiIsHidden) {
                        Text("lc.appSettings.hideApp".loc)
                    }
                    .onChange(of: model.uiIsHidden) { _, _ in
                        Task { await toggleHidden() }
                    }
                    .transition(.opacity.combined(with: .slide)) 
                }
            } footer: {
                if model.uiIsLocked {
                    Text("lc.appSettings.hideAppDesc".loc)
                        .transition(.opacity.combined(with: .slide))
                }
            }
            
            Section {
                Picker(selection: $model.uiIsMultitaskModeSpecificed) {
                    Text("lc.common.default".loc).tag(MultitaskSpecified.default)
                    Text("lc.common.no".loc).tag(MultitaskSpecified.no)
                    Text("lc.common.yes".loc).tag(MultitaskSpecified.yes)
                } label: {
                    Text("lc.appBanner.multitask".loc)
                }
                .disabled(model.uiClassicMode || model.uiIs32bit)

                if model.uiClassicMode && !model.uiIs32bit {
                    Button("Switch to Multitask Mode…") {
                        pendingModeSwitch = .toMultitaskMode
                    }
                    .font(.subheadline)
                }
            } footer: {
                if model.uiIs32bit {
                    Text("32-bit apps run under emulation and cannot use Multitask mode.")
                } else if model.uiClassicMode {
                    Text("Multitask is disabled while Classic Mode is enabled. Classic Mode and Multitask are mutually exclusive.")
                }
            }
            
            Section {
                NavigationLink {
                    if let supportedLanguage = model.supportedLanguages {
                        Form {
                            Picker(selection: $model.uiSelectedLanguage) {
                                Text("lc.common.auto".loc).tag("")
                                
                                ForEach(supportedLanguage, id:\.self) { language in
                                    if language != "Base" {
                                        VStack(alignment: .leading) {
                                            Text(Locale(identifier: language).localizedString(forIdentifier: language) ?? language)
                                            Text("\(Locale.current.localizedString(forIdentifier: language) ?? "") - \(language)")
                                                .font(.footnote)
                                                .foregroundStyle(.gray)
                                        }
                                        .tag(language)
                                    }

                                }
                            } label: {
                                Text("lc.common.language".loc)
                            }
                            .pickerStyle(.inline)
                        }

                    } else {
                        Text("lc.common.loading".loc)
                            .onAppear() {
                                Task{ loadSupportedLanguages() }
                            }
                    }
                } label: {
                    HStack {
                        Text("lc.common.language".loc)
                        Spacer()
                        if model.uiSelectedLanguage == "" {
                            Text("lc.common.auto".loc)
                                .foregroundStyle(.gray)
                        } else {
                            Text(Locale.current.localizedString(forIdentifier: model.uiSelectedLanguage) ?? model.uiSelectedLanguage)
                                .foregroundStyle(.gray)
                        }
                    }
                    
                }
            }
            
            Section {
                Toggle(isOn: $model.uiFixFilePickerNew) {
                    Text("lc.appSettings.fixFilePickerNew".loc)
                }
                .disabled(isModuleLoaderDisabled)
                Toggle(isOn: $model.uiFixLocalNotification) {
                    Text("lc.appSettings.fixLocalNotification".loc)
                }
                .disabled(isModuleLoaderDisabled)
                Toggle(isOn: $model.uiFixBackgroundTaskIdentifiers) {
                    Text("lc.appSettings.fixBackgroundTaskIdentifiers".loc)
                }
                .disabled(isModuleLoaderDisabled)
                Toggle(isOn: $model.uiUseLCBundleId) {
                    Text("lc.appSettings.useLCBundleId".loc)
                }
            } header: {
                Text("lc.appSettings.fixes".loc)
            } footer: {
                if isModuleLoaderDisabled {
                    Text("File Picker, Local Notification, and Background Task fixes require ModuleLoader to be enabled.\n\n\("lc.appSettings.useLCBundleIdDesc".loc)")
                } else {
                    Text("lc.appSettings.useLCBundleIdDesc".loc)
                }
            }
            
            if SharedModel.isPhone {
                Section {
                    Picker(selection: $model.uiOrientationLock) {
                        Text("lc.common.disabled".loc).tag(LCOrientationLock.Disabled)
                        Text("lc.apppSettings.orientationLock.landscape".loc).tag(LCOrientationLock.Landscape)
                        Text("lc.apppSettings.orientationLock.portrait".loc).tag(LCOrientationLock.Portrait)
                    } label: {
                        Text("lc.apppSettings.orientationLock".loc)
                    }
                    .disabled(isModuleLoaderDisabled || isEffectiveMultitaskActive)
                } footer: {
                    if isModuleLoaderDisabled && isEffectiveMultitaskActive {
                        Text("Orientation Lock requires ModuleLoader and is unavailable while Multitask mode is active.")
                    } else if isModuleLoaderDisabled {
                        Text("Orientation Lock requires ModuleLoader to be enabled.")
                    } else if isEffectiveMultitaskActive {
                        Text("Orientation Lock is disabled while Multitask mode is active.")
                    }
                }
            }
            
            modulesAndLoaderSection

            containerIsolationSection

            Section {
                Toggle("Enable Developer Live Debugging Mode", isOn: $model.uiDebugModeEnabled)
                Button {
                    sharedModel.activeDebugApp = model
                    dismiss()
                } label: {
                    Label("Launch in Debug Studio", systemImage: "ladybug.fill")
                }
                .buttonStyle(.glassProminent)
            } header: {
                Text("Developer Live Debugging")
            } footer: {
                Text("Runs the app in a resizable centered frame surrounded by real-time Console, HTTP Sniffer, UI X-Ray, Tap Inspector, Dylib/ObjC Browser, Sandbox/Keychain Viewer, and toggleable Mac Local Network access.")
            }
            
            Section {
                Toggle(isOn: $model.uiClassicMode) {
                    Text("lc.appSettings.classicMode".loc)
                }
                .disabled(model.uiIs32bit || model.uiIsMultitaskModeSpecificed == .yes)

                if model.uiIsMultitaskModeSpecificed == .yes && !model.uiIs32bit {
                    Button("Switch to Classic Mode…") {
                        pendingModeSwitch = .toClassicMode
                    }
                    .font(.subheadline)
                }
            } footer: {
                if model.uiIs32bit {
                    Text("32-bit apps run under emulation and cannot use Classic Mode.")
                } else if model.uiIsMultitaskModeSpecificed == .yes {
                    Text("Classic Mode is disabled while Multitask override is set to Yes. Classic Mode and Multitask are mutually exclusive.")
                } else {
                    Text("lc.appSettings.classicModeDesc".loc)
                }
            }
            
            Section {
                Toggle(isOn: $model.uiSpoofSDKVersion) {
                    Text("lc.appSettings.spoofSDKVersion".loc)
                }
                .disabled(model.uiIs32bit)
            } footer: {
                if model.uiIs32bit {
                    Text("SDK version spoofing is unavailable for 32-bit emulated apps.")
                } else {
                    Text("lc.appSettings.fspoofSDKVersionDesc".loc)
                }
            }

            
            Section {
                Toggle(isOn: $model.uiDoSymlinkInbox) {
                    Text("lc.appSettings.fixFilePicker".loc)
                }
                .disabled(isModuleLoaderDisabled)
            } footer: {
                if isModuleLoaderDisabled {
                    Text("Requires ModuleLoader to be enabled.\n\n\("lc.appSettings.fixFilePickerDesc".loc)")
                } else {
                    Text("lc.appSettings.fixFilePickerDesc".loc)
                }
            }
            
            Section {
                if model.uiDontSign {
                    inlineWarningRow("Signing is currently skipped for this app (Don't Sign). Tap Force Re-sign below to clear Don't Sign and sign the bundle with your certificate.")
                }

                Button("lc.appSettings.forceSign".loc) {
                    Task { await forceResign() }
                }
                .disabled(isAppOrContainerRunning || model.uiIs32bit)
            } header: {
                Text("Signing")
            } footer: {
                if model.uiIs32bit {
                    Text("32-bit apps run under emulation and are not signed.")
                } else {
                    Text("lc.appSettings.forceSignDesc".loc)
                }
            }

            Section {
                if isStorageLoading {
                    HStack {
                        ProgressView()
                            .progressViewStyle(.circular)
                        Text("lc.storage.calculating".loc)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    storageRow(title: "App Original Size", bytes: appOriginalSizeBytes)
                    storageRow(title: "App Data", bytes: appDataSizeBytes)
                    storageRow(title: "Total", bytes: appTotalSizeBytes, emphasize: true)
                    storageRow(title: "Reclaimable Cache & Temp", bytes: reclaimableCacheBytes)
                }

                Button {
                    Task { await clearAppCacheAndTemp() }
                } label: {
                    if isClearingCacheAndTemp {
                        HStack {
                            ProgressView()
                                .progressViewStyle(.circular)
                            Text("Clearing...")
                        }
                    } else {
                        Label("Clear Cache & Temp", systemImage: "eraser.line.dashed")
                    }
                }
                .disabled(isClearingCacheAndTemp || isStorageLoading || isAppOrContainerRunning)
                
                Toggle("Auto Clean Cache & Temp on Launch", isOn: $model.uiAutoCleanCacheOnLaunch)
                
                if model.uiAutoCleanCacheOnLaunch {
                    storageRow(title: "Saved This Week", bytes: appInfo.autoCleanBytesSaved(inLastDays: 7))
                    storageRow(title: "Saved This Month", bytes: appInfo.autoCleanBytesSaved(inLastDays: 30))
                    storageRow(title: "Saved Total", bytes: appInfo.autoCleanTotalBytesSaved)
                    storageRow(title: "Last Clean Saved", bytes: appInfo.lastAutoCleanBytesSaved())
                    HStack {
                        Text("Last Cleaned")
                        Spacer()
                        Text(formatDate(date: appInfo.lastAutoCleanDate))
                            .foregroundStyle(.secondary)
                    }
                    
                    Button(role: .destructive) {
                        resetAutoCleanStats()
                    } label: {
                        Text("Reset Auto-Clean Stats")
                    }
                }
            } header: {
                Text("App Storage")
            } footer: {
                Text("Safely clears Library/Caches and temporary files without deleting logins, documents, settings, or app icons. Auto-clean runs at launch for apps that enable it.")
            }
            
            Section {
                HStack {
                    Text("lc.appList.sort.lastLaunched".loc)
                    Spacer()
                    Text(formatDate(date: appInfo.lastLaunched))
                        .foregroundStyle(.gray)
                }
                HStack {
                    Text("lc.appList.sort.installationDate".loc)
                    Spacer()
                    Text(formatDate(date: appInfo.installationDate))
                        .foregroundStyle(.gray)
                }
            } header: {
                Text("lc.common.statistics".loc)
            }

        }
        .navigationTitle(model.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, action: {
            })
        } message: {
            Text(errorInfo)
        }
        .alert("lc.common.success".loc, isPresented: $successShow) {
            Button("lc.common.ok".loc, action: {
            })
        } message: {
            Text(successInfo)
        }
        
        .textFieldAlert(
            isPresented: $renameFolderInput.show,
            title: "lc.common.enterNewFolderName".loc,
            text: $renameFolderInput.initVal,
            placeholder: "",
            action: { newText in
                renameFolderInput.close(result: newText ?? "")
            },
            actionCancel: {_ in
                renameFolderInput.close(result: "")
            }
        )
        .alert("lc.appSettings.toSharedApp".loc, isPresented: $moveToAppGroupAlert.show) {
            Button {
                self.moveToAppGroupAlert.close(result: true)
            } label: {
                Text("lc.common.move".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                self.moveToAppGroupAlert.close(result: false)
            }
        } message: {
            Text("lc.appSettings.toSharedAppDesc".loc)
        }
        .alert("lc.appSettings.toPrivateApp".loc, isPresented: $moveToPrivateDocAlert.show) {
            Button {
                self.moveToPrivateDocAlert.close(result: true)
            } label: {
                Text("lc.common.move".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                self.moveToPrivateDocAlert.close(result: false)
            }
        } message: {
            Text("lc.appSettings.toPrivateAppDesc".loc)
        }
        .alert("lc.appSettings.forceSign".loc, isPresented: $signUnsignedAlert.show) {
            Button {
                self.signUnsignedAlert.close(result: true)
            } label: {
                Text("lc.common.ok".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                self.signUnsignedAlert.close(result: false)
            }
        } message: {
            Text("lc.appSettings.signUnsignedDesc".loc)
        }
        .alert("lc.appSettings.addExternalNonLocalContainer".loc, isPresented: $addExternalNonLocalContainerWarningAlert.show) {
            Button {
                self.addExternalNonLocalContainerWarningAlert.close(result: true)
            } label: {
                Text("lc.common.continue".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                self.addExternalNonLocalContainerWarningAlert.close(result: false)
            }
        } message: {
            Text("lc.appSettings.addExternalNonLocalContainerWarningAlert".loc)
        }
        .alert(
            pendingModeSwitch == .toClassicMode ? "Switch to Classic Mode?" : "Switch to Multitask Mode?",
            item: $pendingModeSwitch
        ) { target in
            Button(target == .toClassicMode ? "Use Classic Mode" : "Use Multitask Mode") {
                switch target {
                case .toClassicMode:
                    model.uiIsMultitaskModeSpecificed = .default
                    model.uiClassicMode = true
                case .toMultitaskMode:
                    model.uiClassicMode = false
                    model.uiIsMultitaskModeSpecificed = .yes
                }
            }
            Button("lc.common.cancel".loc, role: .cancel) {}
        } message: { target in
            if target == .toClassicMode {
                Text("This clears the Multitask override for \(model.displayName) and enables Classic Mode.")
            } else {
                Text("This disables Classic Mode for \(model.displayName) and sets Multitask mode to Yes.")
            }
        }
        .alert(
            "Reduced Dyld Stealth",
            item: $pendingStealthConflict
        ) { action in
            switch action {
            case .enableGlobalExport:
                Button("Enable Anyway") {
                    model.uiExportModuleSymbolsGlobally = true
                }
                Button("lc.common.cancel".loc, role: .cancel) {}
            case .enableHideLiveContainer:
                Button("Enable & Disable Global Export") {
                    model.uiExportModuleSymbolsGlobally = false
                    model.uiHideLiveContainer = true
                }
                Button("Enable Both Anyway") {
                    model.uiHideLiveContainer = true
                }
                Button("lc.common.cancel".loc, role: .cancel) {}
            }
        } message: { _ in
            Text("Exporting module symbols globally (RTLD_GLOBAL) exposes module symbols in the global dyld namespace and reduces dyld stealth while Hide LiveContainer is enabled.")
        }
        .sheet(isPresented: $selectUnusedContainerSheetShow) {
            LCSelectContainerView(isPresent: $selectUnusedContainerSheetShow, delegate: self)
        }
        .fileImporter(isPresented: $choosingStorage, allowedContentTypes: [.folder]) { result in
            Task { await importDataStorage(result: result) }
        }
        .task(id: model.uiContainers.count) {
            await refreshAppStorageMetrics()
        }
        .onChange(of: model.metadataRevision) { _, _ in
            if let relativeBundlePath = appInfo.relativeBundlePath {
                LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: true)
            }
        }
        .onChange(of: sharedModel.apps) { _, newApps in
            dismissIfAppBundleWasReplaced(in: newApps + sharedModel.hiddenApps)
        }
        .onChange(of: sharedModel.hiddenApps) { _, newHiddenApps in
            dismissIfAppBundleWasReplaced(in: sharedModel.apps + newHiddenApps)
        }
    }

    private func dismissIfAppBundleWasReplaced(in allApps: [LCAppModel]) {
        guard let relPath = appInfo.relativeBundlePath else { return }
        if let current = allApps.first(where: { $0.appInfo.relativeBundlePath == relPath }), current !== model {
            dismiss()
        }
    }

    @ViewBuilder
    private var modulesAndLoaderSection: some View {
        Section {
            if model.uiDontInjectModuleLoader, let moduleFolder = model.uiModuleFolder, !moduleFolder.isEmpty {
                inlineWarningRow("Selected module folder is ignored while Don't Inject ModuleLoader is enabled.")
            }

            Toggle(isOn: $model.uiDontInjectModuleLoader) {
                Text("lc.appSettings.dontInjectModuleLoader".loc)
            }
            .disabled(model.uiModuleLoaderInjectFailed)

            if model.uiModuleLoaderInjectFailed {
                Text("Disabled automatically — this binary's Mach-O header has no free space for a load command.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if model.uiDontInjectModuleLoader {
                Toggle(isOn: $model.uiDontLoadModuleLoader) {
                    Text("lc.appSettings.dontLoadModuleLoader".loc)
                }

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(model.uiDontLoadModuleLoader ? .orange : .secondary)
                        .font(.caption)
                        .padding(.top, 2)
                    Text("Enabling Don't Load ModuleLoader disables LiveContainer runtime fixes (File Picker, Notifications, Background Tasks, Orientation Lock), WebView isolation, Strict Mode, and Spoof Profiles.")
                        .font(.caption)
                        .foregroundStyle(model.uiDontLoadModuleLoader ? .orange : .secondary)
                }
                .padding(.vertical, 2)
            } else {
                Toggle(isOn: exportModuleSymbolsGloballyBinding) {
                    Text("lc.appSettings.exportModuleSymbolsGlobally".loc)
                }
            }
        } header: {
            Text("lc.appSettings.modulesAndLoader".loc)
        } footer: {
            if !model.uiDontInjectModuleLoader {
                Text("lc.appSettings.exportModuleSymbolsGloballyDesc".loc)
            } else if !model.uiDontLoadModuleLoader {
                Text("Late-loaded mode: ModuleLoader hooks still run before main(), after early static initializers, while user modules are not loaded.")
            }
        }
    }

    @ViewBuilder
    private var containerIsolationSection: some View {
        Section {
            Toggle(isOn: hideLiveContainerBinding) {
                Text("lc.appSettings.hideLiveContainer".loc)
            }

            if model.uiHideLiveContainer && model.uiExportModuleSymbolsGlobally && !model.uiDontInjectModuleLoader {
                inlineWarningRow("Exporting module symbols globally (RTLD_GLOBAL) contradicts symbol isolation while Hide LiveContainer from dyld API is enabled.")
            }

            if model.uiHideLiveContainer && model.uiDebugModeEnabled {
                inlineWarningRow("Live Debugging opens a local server and injects debug hooks while Hide LiveContainer from dyld API is enabled.")
            }

            if model.uiDontInjectModuleLoader && model.uiDontLoadModuleLoader && model.uiDebugModeEnabled {
                inlineWarningRow("Live Debugging overrides \"Don't Load ModuleLoader\" and loads ModuleLoader at launch.")
            }
        } header: {
            Text("lc.appSettings.containerIsolation".loc)
        } footer: {
            Text("lc.appSettings.hideLiveContainerDesc".loc)
        }
    }

    @ViewBuilder
    private func inlineWarningRow(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.caption)
                .padding(.top, 2)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    func storageRow(title: String, bytes: Int64?, emphasize: Bool = false) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(formatStorageSize(bytes))
                .font(emphasize ? .body.weight(.semibold) : .body)
                .foregroundStyle(.secondary)
        }
    }

    func formatStorageSize(_ bytes: Int64?) -> String {
        guard let bytes else {
            return "lc.common.unknown".loc
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    func refreshAppStorageMetrics() async {
        guard !isStorageLoading else {
            return
        }
        guard let bundlePath = appInfo.bundlePath() else {
            appOriginalSizeBytes = nil
            appDataSizeBytes = nil
            appTotalSizeBytes = nil
            reclaimableCacheBytes = nil
            return
        }

        isStorageLoading = true
        defer { isStorageLoading = false }

        let containerTargets = model.uiContainers.map { container in
            LCAppContainerTarget(url: container.containerURL, needsSecurityScope: container.storageBookMark != nil)
        }

        do {
            let metrics = try await Task.detached(priority: .utility) {
                try lcCalculateAppStorageMetrics(bundlePath: bundlePath, containerTargets: containerTargets)
            }.value
            appOriginalSizeBytes = metrics.appOriginalSize
            appDataSizeBytes = metrics.appDataSize
            appTotalSizeBytes = metrics.totalSize
            reclaimableCacheBytes = await LCCacheCleaner.estimateReclaimableBytes(for: model)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func clearAppCacheAndTemp() async {
        guard !isClearingCacheAndTemp else {
            return
        }
        guard !isAppOrContainerRunning else {
            errorInfo = "Stop the running app before clearing its cache and temporary files."
            errorShow = true
            return
        }

        isClearingCacheAndTemp = true
        defer { isClearingCacheAndTemp = false }

        let summary = await LCCacheCleaner.cleanApp(model)
        if let relativeBundlePath = appInfo.relativeBundlePath {
            LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: false)
        }
        LCAppStorageSizeStore.shared.requestScan(for: model, highPriority: true)

        if summary.bytesFreed > 0 || summary.itemsRemoved > 0 {
            let freedText = LCAppStorageSizeStore.formatBytes(summary.bytesFreed)
            if !summary.skippedRunningContainers.isEmpty {
                successInfo = "Cleared \(summary.itemsRemoved) cache/temp item(s), freed \(freedText) (\(summary.skippedRunningContainers.count) running container(s) skipped)."
            } else {
                successInfo = "Cleared \(summary.itemsRemoved) cache/temp item(s), freed \(freedText)."
            }
        } else if !summary.skippedRunningContainers.isEmpty {
            successInfo = "Skipped \(summary.skippedRunningContainers.count) running container(s). Stop the app first to clear its cache."
        } else if let firstWarning = summary.warnings.first {
            successInfo = firstWarning
        } else {
            successInfo = "No cache/temp files were found."
        }
        successShow = true
        await refreshAppStorageMetrics()
    }

    func resetAutoCleanStats() {
        appInfo.resetAutoCleanStats()
        model.objectWillChange.send()
        successInfo = "Auto-clean stats reset."
        successShow = true
    }

    func createFolder() async {
        let newName = NSUUID().uuidString
        guard let displayName = await renameFolderInput.open(initVal: newName), displayName != "" else {
            return
        }
        let fm = FileManager()
        let dest : URL
        if model.uiIsShared {
            dest = LCPath.lcGroupDataPath.appendingPathComponent(newName)
        } else {
            dest = LCPath.dataPath.appendingPathComponent(newName)
        }
        
        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        
        sharedModel.appDataFolderNames.append(newName)
        let newContainer = LCContainer.makeNewContainer(folderName: newName, name: displayName, isShared: model.uiIsShared)
        let freeKeyChainGroup = LCContainer.allocateKeychainGroupId(excluding: model.uiContainers)

        model.uiContainers.append(newContainer)
        if model.uiSelectedContainer == nil {
            model.uiSelectedContainer = newContainer;
        }
        if model.uiDefaultDataFolder == nil {
            model.uiDefaultDataFolder = newName
            appInfo.dataUUID = newName
        }
        appInfo.containers = model.uiContainers;
        newContainer.makeLCContainerInfoPlist(appIdentifier: appInfo.bundleIdentifier()!, keychainGroupId: freeKeyChainGroup)
        if let relativeBundlePath = appInfo.relativeBundlePath {
            LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: false)
        }
    }
    
    func importDataStorage(result: Result<URL, any Error>) async {
        do {
            let url = try result.get()
            guard url.startAccessingSecurityScopedResource() else {
                errorInfo = "unable to access directory, startAccessingSecurityScopedResource returns false"
                errorShow = true
                return
            }
            defer {
                url.stopAccessingSecurityScopedResource()
            }
            let path = url.path
            let fm = FileManager.default
            let _ = try fm.contentsOfDirectory(atPath: path)

            let v = try url.resourceValues(forKeys: [
                .volumeIsLocalKey,
                .volumeIsInternalKey,
            ])
            if !(v.volumeIsLocal == true && v.volumeIsInternal == true) {
                guard let doAdd = await addExternalNonLocalContainerWarningAlert.open(), doAdd else {
                    return
                }
            }
            
            guard let bookmark = LCUtils.bookmark(for: url) else {
                errorInfo = "Unable to generate a bookmark for the selected URL!"
                errorShow = true
                return
            }
            
            var container: LCContainer? = nil
            if fm.fileExists(atPath: url.appendingPathComponent("LCContainerInfo.plist").path) {
                let plistInfo = try PropertyListSerialization.propertyList(from: Data(contentsOf: url.appendingPathComponent("LCContainerInfo.plist")), format: nil)
                if let plistInfo = plistInfo as? [String : Any] {
                    let name = plistInfo["name"] as? String ?? plistInfo["folderName"] as? String ?? url.lastPathComponent
                    container = LCContainer(infoDict: ["folderName": url.lastPathComponent, "name": name, "bookmarkData":bookmark], isShared: false)
                }
            }
            if container == nil {
                // it's an empty folder, we assign a new keychain group and global default profile preset to it.
                let freshContainer = LCContainer.makeNewContainer(
                    folderName: url.lastPathComponent,
                    name: url.lastPathComponent,
                    isShared: false,
                    bookmarkData: bookmark,
                    resolvedContainerURL: url
                )
                freshContainer.bookmarkResolved = true
                container = freshContainer
                let freeKeyChainGroup = LCContainer.allocateKeychainGroupId(excluding: model.uiContainers)

                if container!.bookmarkResolved {
                    container!.makeLCContainerInfoPlist(appIdentifier: appInfo.bundleIdentifier()!, keychainGroupId: freeKeyChainGroup)
                }
            }
            model.uiContainers.append(container!)
            appInfo.containers = model.uiContainers;
            if model.uiSelectedContainer == nil {
                model.uiSelectedContainer = container;
            }
            if model.uiDefaultDataFolder == nil {
                model.uiDefaultDataFolder = url.lastPathComponent
                appInfo.dataUUID = url.lastPathComponent
            }
            if let relativeBundlePath = appInfo.relativeBundlePath {
                LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: false)
            }

        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func moveToAppGroup() async {
        guard !isAppOrContainerRunning else {
            errorInfo = "Stop the running app in Multitask before moving it to Shared Apps."
            errorShow = true
            return
        }
        for container in appInfo.containers {
            if let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
                errorInfo = "lc.appSettings.appOpenInOtherLc %@ %@".localizeWithFormat(runningLC, runningLC)
                errorShow = true
                return
            }
        }
        
        guard let result = await moveToAppGroupAlert.open(), result else {
            return
        }
        
        do {
            try await Self.performMoveToAppGroup(model: model, sharedModel: sharedModel)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    static func performMoveToAppGroup(model: LCAppModel, sharedModel: SharedModel) async throws {
        let appInfo = model.appInfo
        for container in appInfo.containers {
            if let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
                throw "lc.appSettings.appOpenInOtherLc %@ %@".localizeWithFormat(runningLC, runningLC)
            }
        }
        guard let bundlePath = appInfo.bundlePath(),
              let relativeBundlePath = appInfo.relativeBundlePath,
              !bundlePath.isEmpty,
              !relativeBundlePath.isEmpty else {
            throw "Unable to locate app bundle path."
        }

        try LCPath.ensureAppGroupPaths()

        var moves: [(URL, URL)] = []
        let destinationBundleURL = LCPath.lcGroupBundlePath.appendingPathComponent(relativeBundlePath)
        moves.append((URL(fileURLWithPath: bundlePath), destinationBundleURL))
        for container in model.uiContainers where container.storageBookMark == nil {
            moves.append((
                LCPath.dataPath.appendingPathComponent(container.folderName),
                LCPath.lcGroupDataPath.appendingPathComponent(container.folderName)
            ))
        }
        let moduleFolder = appInfo.moduleFolder
        if let moduleFolder, !moduleFolder.isEmpty {
            moves.append((
                LCPath.modulePath.appendingPathComponent(moduleFolder),
                LCPath.lcGroupModulePath.appendingPathComponent(moduleFolder)
            ))
        }

        let pendingMoves = moves
        try await lcRunOffMain {
            try LCUtils.moveFilesAtomicallyAfterPreflight(pendingMoves)
        }

        for container in model.uiContainers where container.storageBookMark == nil {
            sharedModel.appDataFolderNames.removeAll(where: { $0 == container.folderName })
            container.isShared = true
        }
        if let moduleFolder, !moduleFolder.isEmpty {
            sharedModel.moduleFolderNames.removeAll(where: { $0 == moduleFolder })
        }

        appInfo.setBundlePath(destinationBundleURL.path)
        appInfo.isShared = true
        model.uiIsShared = true
        LCLaunchCatalogSync.syncFromSharedModel()
        LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: true)
        for container in model.uiContainers where container.storageBookMark == nil {
            LCAppStorageSizeStore.shared.invalidateContainer(folderName: container.folderName)
        }
    }
    
    func movePrivateDoc() async {
        guard !isAppOrContainerRunning else {
            errorInfo = "Stop the running app in Multitask before moving it to Private Apps."
            errorShow = true
            return
        }
        for container in appInfo.containers {
            if let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {                
                errorInfo = "lc.appSettings.appOpenInOtherLc %@ %@".localizeWithFormat(runningLC, runningLC)
                errorShow = true
                return
            }
        }

        guard let result = await moveToPrivateDocAlert.open(), result else {
            return
        }
        
        do {
            try await Self.performMoveToPrivateDoc(model: model, sharedModel: sharedModel)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    static func performMoveToPrivateDoc(model: LCAppModel, sharedModel: SharedModel) async throws {
        let appInfo = model.appInfo
        for container in appInfo.containers {
            if let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
                throw "lc.appSettings.appOpenInOtherLc %@ %@".localizeWithFormat(runningLC, runningLC)
            }
        }
        guard let bundlePath = appInfo.bundlePath(),
              let relativeBundlePath = appInfo.relativeBundlePath,
              !bundlePath.isEmpty,
              !relativeBundlePath.isEmpty else {
            throw "Unable to locate app bundle path."
        }

        var moves: [(URL, URL)] = []
        let destinationBundleURL = LCPath.bundlePath.appendingPathComponent(relativeBundlePath)
        moves.append((URL(fileURLWithPath: bundlePath), destinationBundleURL))
        for container in model.uiContainers where container.storageBookMark == nil {
            moves.append((
                LCPath.lcGroupDataPath.appendingPathComponent(container.folderName),
                LCPath.dataPath.appendingPathComponent(container.folderName)
            ))
        }
        let moduleFolder = appInfo.moduleFolder
        if let moduleFolder, !moduleFolder.isEmpty {
            moves.append((
                LCPath.lcGroupModulePath.appendingPathComponent(moduleFolder),
                LCPath.modulePath.appendingPathComponent(moduleFolder)
            ))
        }

        let pendingMoves = moves
        try await lcRunOffMain {
            try LCUtils.moveFilesAtomicallyAfterPreflight(pendingMoves)
        }

        for container in model.uiContainers where container.storageBookMark == nil {
            sharedModel.appDataFolderNames.append(container.folderName)
        }
        if let moduleFolder, !moduleFolder.isEmpty {
            sharedModel.moduleFolderNames.append(moduleFolder)
            model.uiModuleFolder = moduleFolder
        }

        appInfo.setBundlePath(destinationBundleURL.path)
        appInfo.isShared = false
        model.uiIsShared = false
        for container in model.uiContainers {
            container.isShared = false
        }
        LCLaunchCatalogSync.syncFromSharedModel()
        LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: true)
        for container in model.uiContainers where container.storageBookMark == nil {
            LCAppStorageSizeStore.shared.invalidateContainer(folderName: container.folderName)
        }
    }
    
    func loadSupportedLanguages() {
        do {
            try model.loadSupportedLanguages()
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
    }
    
    func toggleHidden() async {
        await model.toggleHidden()
    }
    
    func forceResign() async {
        if model.uiDontSign {
            guard let result = await signUnsignedAlert.open(), result else {
                return
            }
            model.uiDontSign = false
        }
        
        do {
            try await model.forceResign()
            if let relativeBundlePath = appInfo.relativeBundlePath {
                LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: true)
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    func formatDate(date: Date?) -> String {
        guard let date else {
            return "lc.common.unknown".loc
        }
        
        let formatter1 = DateFormatter()
        formatter1.dateStyle = .short
        formatter1.timeStyle = .medium
        return formatter1.string(from: date)
    
    }
}

struct LCAppContainerTarget: Sendable {
    let url: URL
    let needsSecurityScope: Bool
}

struct LCAppStorageMetrics: Sendable {
    let appOriginalSize: Int64
    let appDataSize: Int64
    let totalSize: Int64
}

struct LCCacheCleanupResult: Sendable {
    let removedItemCount: Int
    let removedBytes: Int64
    
    static let empty = LCCacheCleanupResult(removedItemCount: 0, removedBytes: 0)
    
    static func +(lhs: LCCacheCleanupResult, rhs: LCCacheCleanupResult) -> LCCacheCleanupResult {
        LCCacheCleanupResult(
            removedItemCount: lhs.removedItemCount + rhs.removedItemCount,
            removedBytes: lhs.removedBytes + rhs.removedBytes
        )
    }
}

func lcCalculateAppStorageMetrics(bundlePath: String, containerTargets: [LCAppContainerTarget]) throws -> LCAppStorageMetrics {
    let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
    let appBundleSize = (try? lcCalculateItemSize(at: bundleURL)) ?? 0
    let generatedCacheSize = lcCalculateGeneratedBundleCacheSize(bundleURL: bundleURL)
    let appOriginalSize = max(0, appBundleSize - generatedCacheSize)

    var appDataSize: Int64 = 0
    for target in containerTargets {
        let didAccess: Bool
        if target.needsSecurityScope {
            didAccess = target.url.startAccessingSecurityScopedResource()
            if !didAccess {
                continue
            }
        } else {
            didAccess = false
        }

        appDataSize += (try? lcCalculateItemSize(at: target.url)) ?? 0

        if didAccess {
            target.url.stopAccessingSecurityScopedResource()
        }
    }

    return LCAppStorageMetrics(
        appOriginalSize: appOriginalSize,
        appDataSize: appDataSize,
        totalSize: appOriginalSize + appDataSize
    )
}

func lcCalculateGeneratedBundleCacheSize(bundleURL: URL) -> Int64 {
    let generatedCacheFileNames = [
        "LCAppIconLight.png",
        "LCAppIconDark.png",
        "LiveContainer.tmp"
    ]
    return generatedCacheFileNames.reduce(into: Int64(0)) { partialResult, fileName in
        let fileURL = bundleURL.appendingPathComponent(fileName)
        partialResult += (try? lcCalculateItemSize(at: fileURL)) ?? 0
    }
}

func lcCalculateItemSize(at url: URL) throws -> Int64 {
    let fm = FileManager.default
    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
        return 0
    }

    let resourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey,
        .totalFileAllocatedSizeKey,
        .fileAllocatedSizeKey,
        .fileSizeKey
    ]

    if !isDirectory.boolValue {
        do {
            let values = try url.resourceValues(forKeys: resourceKeys)
            guard values.isRegularFile == true else {
                return 0
            }
            let fileSize = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0
            return Int64(fileSize)
        } catch {
            if lcIsNoSuchFileError(error) {
                return 0
            }
            throw error
        }
    }

    guard let enumerator = fm.enumerator(
        at: url,
        includingPropertiesForKeys: Array(resourceKeys),
        options: [],
        errorHandler: nil
    ) else {
        return 0
    }

    var totalSize: Int64 = 0
    for case let fileURL as URL in enumerator {
        do {
            let values = try fileURL.resourceValues(forKeys: resourceKeys)
            guard values.isRegularFile == true else {
                continue
            }
            let fileSize = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0
            totalSize += Int64(fileSize)
        } catch {
            if lcIsNoSuchFileError(error) {
                continue
            }
            throw error
        }
    }
    return totalSize
}

func lcClearAppCacheAndTemp(bundlePath: String, containerTargets: [LCAppContainerTarget]) throws -> LCCacheCleanupResult {
    let bundleURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
    var cleanupResult = LCCacheCleanupResult.empty
    
    cleanupResult = cleanupResult + (try lcRemoveItemIfExists(at: bundleURL.appendingPathComponent("LiveContainer.tmp")))

    for target in containerTargets {
        let didAccess: Bool
        if target.needsSecurityScope {
            didAccess = target.url.startAccessingSecurityScopedResource()
            if !didAccess {
                continue
            }
        } else {
            didAccess = false
        }

        cleanupResult = cleanupResult + (try lcClearDirectoryContentsIfExists(at: target.url.appendingPathComponent("Library/Caches", isDirectory: true)))
        cleanupResult = cleanupResult + (try lcClearDirectoryContentsIfExists(at: target.url.appendingPathComponent("tmp", isDirectory: true)))

        if didAccess {
            target.url.stopAccessingSecurityScopedResource()
        }
    }

    return cleanupResult
}

func lcClearDirectoryContentsIfExists(at directoryURL: URL) throws -> LCCacheCleanupResult {
    let fm = FileManager.default
    let resolvedURL: URL
    if let destination = try? fm.destinationOfSymbolicLink(atPath: directoryURL.path) {
        if destination.hasPrefix("/") {
            resolvedURL = URL(fileURLWithPath: destination, isDirectory: true)
        } else {
            resolvedURL = directoryURL.deletingLastPathComponent()
                .appendingPathComponent(destination, isDirectory: true)
                .standardizedFileURL
        }
    } else {
        resolvedURL = directoryURL
    }

    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: resolvedURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
        return .empty
    }

    let children: [URL]
    do {
        children = try fm.contentsOfDirectory(
            at: resolvedURL,
            includingPropertiesForKeys: nil,
            options: []
        )
    } catch {
        if lcIsNoSuchFileError(error) {
            return .empty
        }
        throw error
    }

    var removedCount = 0
    var removedBytes: Int64 = 0
    for childURL in children {
        let childSize = (try? lcCalculateItemSize(at: childURL)) ?? 0
        do {
            try fm.removeItem(at: childURL)
            removedCount += 1
            removedBytes += childSize
        } catch {
            if lcIsNoSuchFileError(error) {
                continue
            }
            continue
        }
    }

    return LCCacheCleanupResult(removedItemCount: removedCount, removedBytes: removedBytes)
}

func lcRemoveItemIfExists(at url: URL) throws -> LCCacheCleanupResult {
    let fm = FileManager.default
    guard fm.fileExists(atPath: url.path) else {
        return .empty
    }
    let removedSize = (try? lcCalculateItemSize(at: url)) ?? 0
    do {
        try fm.removeItem(at: url)
    } catch {
        if lcIsNoSuchFileError(error) {
            return .empty
        }
        throw error
    }
    return LCCacheCleanupResult(removedItemCount: 1, removedBytes: removedSize)
}

private func lcIsNoSuchFileError(_ error: Error) -> Bool {
    let nsError = error as NSError
    if nsError.domain == NSCocoaErrorDomain {
        return nsError.code == NSFileNoSuchFileError || nsError.code == NSFileReadNoSuchFileError
    }
    if nsError.domain == NSPOSIXErrorDomain {
        return nsError.code == Int(POSIXErrorCode.ENOENT.rawValue)
    }
    return false
}



extension LCAppSettingsView : LCContainerViewDelegate {
    func isModuleLoaderInjectionDisabled() -> Bool {
        model.uiDontInjectModuleLoader
    }

    func isModuleLoaderLoadDisabled() -> Bool {
        model.uiDontLoadModuleLoader
    }

    func getBundleId() -> String {
        return model.appInfo.bundleIdentifier()!
    }
    
    func unbindContainer(container: LCContainer) {
        model.uiContainers.removeAll { c in
            c === container
        }
        
        // if the deleted container is the default one, we change to another one
        if container.folderName == model.uiDefaultDataFolder && !model.uiContainers.isEmpty{
            setDefaultContainer(container: model.uiContainers[0])
        }
        // if the deleted container is the selected one, we change to the default one
        if model.uiSelectedContainer === container && !model.uiContainers.isEmpty {
            for container in model.uiContainers {
                if container.folderName == model.uiDefaultDataFolder {
                    model.uiSelectedContainer = container
                    break
                }
            }
        }
        
        if model.uiContainers.isEmpty {
            model.uiSelectedContainer = nil
            model.uiDefaultDataFolder = nil
            appInfo.dataUUID = nil
        }
        appInfo.containers = model.uiContainers
        if let relativeBundlePath = appInfo.relativeBundlePath {
            LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: false)
        }
    }
    
    func setDefaultContainer(container newDefaultContainer: LCContainer ) {
        if model.uiSelectedContainer?.folderName == model.uiDefaultDataFolder {
            model.uiSelectedContainer = newDefaultContainer
        }
        
        appInfo.dataUUID = newDefaultContainer.folderName
        model.uiDefaultDataFolder = newDefaultContainer.folderName
        LCLaunchCatalogSync.syncFromSharedModel()
    }
    
    func saveContainer(container: LCContainer) {
        container.makeLCContainerInfoPlist(appIdentifier: appInfo.bundleIdentifier()!, keychainGroupId: container.keychainGroupId)
        appInfo.containers = model.uiContainers
        model.objectWillChange.send()
    }
    
    func getSettingsBundle() -> Bundle? {
        return Bundle(url: URL(fileURLWithPath: appInfo.bundlePath()).appendingPathComponent("Settings.bundle"))
    }
    
    func getContainerURL(container: LCContainer) -> URL {
        let preferencesFolderUrl = container.containerURL.appendingPathComponent("Library/Preferences")
        let fm = FileManager.default
        do {
            let doExist = fm.fileExists(atPath: preferencesFolderUrl.path)
            if !doExist {
                try fm.createDirectory(at: preferencesFolderUrl, withIntermediateDirectories: true)
            }

        } catch {
            errorInfo = "Cannot create Library/Preferences folder!".loc
            errorShow = true
        }
        return container.containerURL
    }
    
}

extension LCAppSettingsView : LCSelectContainerViewDelegate {
    func addContainers(containers: Set<String>) {
        if containers.count + model.uiContainers.count > SharedModel.keychainAccessGroupCount {
            errorInfo = "lc.container.tooMuchContainers".loc
            errorShow = true
            return
        }
        
        for folderName in containers {
            let newContainer = LCContainer(folderName: folderName, name: folderName, isShared: false)
            newContainer.loadName()
            if newContainer.keychainGroupId == -1 {
                let freeKeyChainGroup = LCContainer.allocateKeychainGroupId(excluding: model.uiContainers)
                newContainer.makeLCContainerInfoPlist(appIdentifier: appInfo.bundleIdentifier()!, keychainGroupId: freeKeyChainGroup)
            }

            
            model.uiContainers.append(newContainer)
            if model.uiSelectedContainer == nil {
                model.uiSelectedContainer = newContainer;
            }
            if model.uiDefaultDataFolder == nil {
                model.uiDefaultDataFolder = folderName
                appInfo.dataUUID = folderName
            }


        }
        appInfo.containers = model.uiContainers;
        if let relativeBundlePath = appInfo.relativeBundlePath {
            LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: relativeBundlePath, includeBundle: false)
        }

    }
}
