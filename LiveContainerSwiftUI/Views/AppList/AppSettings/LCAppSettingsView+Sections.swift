//
//  LCAppSettingsView+Sections.swift
//  LiveContainerSwiftUI
//

import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension LCAppSettingsView {
    @ViewBuilder
    var runningBannerSection: some View {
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
    }

    @ViewBuilder
    var dataSection: some View {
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
    }

    @ViewBuilder
    var containersSection: some View {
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
    }

    @ViewBuilder
    var jitAnd32BitSection: some View {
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
    }

    @ViewBuilder
    var lockAndHideSection: some View {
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
    }

    @ViewBuilder
    var multitaskSection: some View {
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
    }

    @ViewBuilder
    var languageSection: some View {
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
    }

    @ViewBuilder
    var fixesSection: some View {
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
    }

    @ViewBuilder
    var orientationLockSection: some View {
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
    }

    @ViewBuilder
    var modulesAndLoaderSection: some View {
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
    var containerIsolationSection: some View {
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
    var liveDebuggingSection: some View {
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
    }

    @ViewBuilder
    var classicModeSection: some View {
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
    }

    @ViewBuilder
    var spoofSDKVersionSection: some View {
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
    }

    @ViewBuilder
    var symlinkInboxSection: some View {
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
    }

    @ViewBuilder
    var signingSection: some View {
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
    }

    @ViewBuilder
    var appStorageSection: some View {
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
    }

    @ViewBuilder
    var statisticsSection: some View {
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

    @ViewBuilder
    func inlineWarningRow(_ message: String) -> some View {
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
