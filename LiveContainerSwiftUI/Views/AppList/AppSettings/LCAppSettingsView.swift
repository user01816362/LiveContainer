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
    let documentPickerCoordinator = DocumentPickerCoordinator()
    @Environment(\.dismiss) var dismiss

    @MainActor
    final class DocumentPickerCoordinator: NSObject, UIDocumentPickerDelegate {
        var onDocumentPicked: (@MainActor (URL) -> Void)?

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onDocumentPicked?(url)
        }
    }
    
    var appInfo : LCAppInfo
    
    @ObservedObject var model : LCAppModel
    

    @StateObject private var renameFolderInput = InputHelper()
    @StateObject private var moveToAppGroupAlert = YesNoHelper()
    @StateObject private var moveToPrivateDocAlert = YesNoHelper()
    @StateObject private var signUnsignedAlert = YesNoHelper()
    @StateObject private var addExternalNonLocalContainerWarningAlert = YesNoHelper()
    @State var choosingStorage = false
    
    @State var errorShow = false
    @State var errorInfo = ""
    @State var successShow = false
    @State var successInfo = ""
    @State var selectUnusedContainerSheetShow = false
    
    @State var appOriginalSizeBytes: Int64?
    @State var appDataSizeBytes: Int64?
    @State var appTotalSizeBytes: Int64?
    @State var reclaimableCacheBytes: Int64?
    @State var isStorageLoading = false
    @State var isClearingCacheAndTemp = false

    @AppStorage("LCLaunchInMultitaskMode") private var globalLaunchInMultitaskMode = false
    @AppStorage("LCIgnoreJITOnLaunch") var globalIgnoreJITOnLaunch = false

    enum ModeSwitchConfirmation: Identifiable {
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

    @State var pendingModeSwitch: ModeSwitchConfirmation?
    @State private var pendingStealthConflict: StealthConflictAction?

    @EnvironmentObject var sharedModel : SharedModel

    var isAppOrContainerRunning: Bool {
        if model.isAppRunning || sharedModel.activeDebugApp == model {
            return true
        }
        return model.uiContainers.contains { container in
            MultitaskManager.isUsing(container: container.folderName)
                || LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil
        }
    }

    var isModuleLoaderDisabled: Bool {
        model.uiDontInjectModuleLoader || model.uiDontLoadModuleLoader
    }

    var isEffectiveMultitaskActive: Bool {
        guard !model.uiClassicMode && !model.uiIs32bit else { return false }
        return model.uiIsMultitaskModeSpecificed == .yes
            || (model.uiIsMultitaskModeSpecificed == .default && globalLaunchInMultitaskMode)
    }

    var exportModuleSymbolsGloballyBinding: Binding<Bool> {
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

    var hideLiveContainerBinding: Binding<Bool> {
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
            runningBannerSection
            dataSection
            containersSection
            jitAnd32BitSection
            lockAndHideSection
            multitaskSection
            languageSection
            fixesSection
            orientationLockSection
            modulesAndLoaderSection
            containerIsolationSection
            liveDebuggingSection
            classicModeSection
            spoofSDKVersionSection
            symlinkInboxSection
            signingSection
            appStorageSection
            statisticsSection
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
            errorInfo = "lc.settings.containerPreferencesFolderError".loc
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
