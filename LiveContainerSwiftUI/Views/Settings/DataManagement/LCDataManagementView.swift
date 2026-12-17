//
//  LCDataManagementView.swift
//  LiveContainer
//
//  Created by s s on 2025/4/18.
//

import SwiftUI

struct LCFolderPath: Sendable {
    var path : URL
    var desc : String
}

struct LCDataManagementView : View {
    @State var folderPaths : [LCFolderPath]
    @State var filzaInstalled = false
    @State var appeared = false
    
    @StateObject private var appFolderRemovalAlert = YesNoHelper()
    @State private var folderRemoveCount = 0
    
    @StateObject private var keyChainRemovalAlert = YesNoHelper()
    @StateObject private var tmpRemovalAlert = YesNoHelper()
    @StateObject private var cacheRemovalAlert = YesNoHelper() 

    
    @State var errorShow = false
    @State var errorInfo = ""
    @State var successShow = false
    @State var successInfo = ""
    @State private var browsedExplorerRoot: LCFileExplorerRoot?
    
    @EnvironmentObject private var sharedModel : SharedModel
    
    init() {
        _folderPaths = State(initialValue: [
            LCFolderPath(path: LCPath.docPath, desc: "Private Container"),
            LCFolderPath(path: LCPath.lcGroupDocPath, desc: "App Group Container"),
            LCFolderPath(path: Bundle.main.bundleURL, desc: "LiveContainer Bundle"),
        ])
    }
    
    var body: some View {
    
        Form {
            Section {
                if sharedModel.multiLCStatus != 2 {
                    Button {
                        moveAppGroupFolderFromPrivateToAppGroup()
                    } label: {
                        Text("lc.settings.appGroupPrivateToShare".loc)
                    }
                    Button {
                        moveAppGroupFolderFromAppGroupToPrivate()
                    } label: {
                        Text("lc.settings.appGroupShareToPrivate".loc)
                    }

                    Button {
                        Task { await moveDanglingFolders() }
                    } label: {
                        Text("lc.settings.moveDanglingFolderOut".loc)
                    }
                    Button(role:.destructive) {
                        Task { await cleanUpUnusedFolders() }
                    } label: {
                        Text("lc.settings.cleanDataFolder".loc)
                    }
                }

                Button(role:.destructive) {
                    Task { await removeKeyChain() }
                } label: {
                    Text("lc.settings.cleanKeychain".loc)
                }

                Button(role:.destructive) {
                    Task { await clearTemporaryFiles() }
                } label: {
                    Text("lc.settings.cleanTmp".loc)
                }
                
                Button(role:.destructive) {
                    Task { await clearCacheFiles() }
                } label: {
                    Text("lc.settings.cleanCaches".loc) 
                }

            }
            
            Section {
                Button {
                    Task { await clearIconCache() }
                } label: {
                    Text("lc.settings.clearIconCache".loc)
                }
            }
            
            Section("Built-In File Explorer") {
                ForEach(folderPaths, id:\.desc) { path in
                    HStack(spacing: 10) {
                        Button {
                            browsedExplorerRoot = LCFileExplorerRoot(
                                title: path.desc,
                                rootURL: path.path,
                                isReadOnly: path.desc == "LiveContainer Bundle",
                                readOnlyReason: path.desc == "LiveContainer Bundle" ? "Signed App Bundle" : nil
                            )
                        } label: {
                            HStack {
                                Label(path.desc, systemImage: "folder.fill")
                                    .foregroundStyle(.primary)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if filzaInstalled {
                            Button {
                                openInFilza(path: path.path)
                            } label: {
                                Text("Filza")
                            }
                            .buttonStyle(.borderless)
                        }
                        Button {
                            copy(text: path.path.path)
                        } label: {
                            Image(systemName: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
        .navigationTitle("lc.settings.dataManagement".loc)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $browsedExplorerRoot) { root in
            LCFileExplorerView(root: root)
        }
        .alert("lc.common.error".loc, isPresented: $errorShow){
        } message: {
            Text(errorInfo)
        }
        .alert("lc.common.success".loc, isPresented: $successShow){
        } message: {
            Text(successInfo)
        }
        .alert("lc.settings.cleanDataFolder".loc, isPresented: $appFolderRemovalAlert.show) {
            if folderRemoveCount > 0 {
                Button(role: .destructive) {
                    appFolderRemovalAlert.close(result: true)
                } label: {
                    Text("lc.common.delete".loc)
                }
            }

            Button("lc.common.cancel".loc, role: .cancel) {
                appFolderRemovalAlert.close(result: false)
            }
        } message: {
            if folderRemoveCount > 0 {
                Text("lc.settings.cleanDataFolderConfirm %lld".localizeWithFormat(folderRemoveCount))
            } else {
                Text("lc.settings.noDataFolderToClean".loc)
            }

        }
        .alert("lc.settings.cleanKeychain".loc, isPresented: $keyChainRemovalAlert.show) {
            Button(role: .destructive) {
                keyChainRemovalAlert.close(result: true)
            } label: {
                Text("lc.common.delete".loc)
            }

            Button("lc.common.cancel".loc, role: .cancel) {
                keyChainRemovalAlert.close(result: false)
            }
        } message: {
            Text("lc.settings.cleanKeychainDesc".loc)
        }
        .alert("lc.settings.cleanTmp".loc, isPresented: $tmpRemovalAlert.show) {
            Button(role: .destructive) {
                tmpRemovalAlert.close(result: true)
            } label: {
                Text("lc.common.delete".loc)
            }

            Button("lc.common.cancel".loc, role: .cancel) {
                tmpRemovalAlert.close(result: false)
            }
        } message: {
            Text("lc.settings.cleanTmpConfirm".loc)
        }
        .alert("lc.settings.cleanCaches".loc, isPresented: $cacheRemovalAlert.show) {
    Button(role: .destructive) {
        cacheRemovalAlert.close(result: true)
    } label: {
        Text("lc.common.delete".loc)
    }

    Button("lc.common.cancel".loc, role: .cancel) {
        cacheRemovalAlert.close(result: false)
    }
} message: {
    Text("lc.settings.cleanCacheConfirm".loc) 
}

        .onAppear {
            onAppearFunc()
        }
    }
    
    func onAppearFunc() {
        if !appeared {
            for app in sharedModel.apps {
                if app.appInfo.bundleIdentifier() == "com.tigisoftware.Filza" {
                    filzaInstalled = true
                    break
                }
            }
            appeared = true
        }
    }
    
    func cleanUpUnusedFolders() async {
        
        var folderNameToAppDict : [String:LCAppModel] = [:]
        for app in sharedModel.apps {
            for container in app.appInfo.containers {
                folderNameToAppDict[container.folderName] = app;
            }
        }
        for app in sharedModel.hiddenApps {
            for container in app.appInfo.containers {
                folderNameToAppDict[container.folderName] = app;
            }
        }
        
        var foldersToDelete : [String]  = []
        for appDataFolderName in sharedModel.appDataFolderNames {
            if folderNameToAppDict[appDataFolderName] == nil {
                foldersToDelete.append(appDataFolderName)
            }
        }
        folderRemoveCount = foldersToDelete.count
        
        guard let result = await appFolderRemovalAlert.open(), result else {
            return
        }
        do {
            let fm = FileManager()
            for folder in foldersToDelete {
                let folderURL = LCPath.dataPath.appendingPathComponent(folder)
                let infoURL = folderURL.appendingPathComponent("LCContainerInfo.plist")
                var keychainGroupId = -1
                if let infoDict = NSDictionary(contentsOf: infoURL) as? [String: Any],
                   let groupNumber = infoDict["keychainGroupId"] as? NSNumber {
                    keychainGroupId = groupNumber.intValue
                }
                let wipeEntireGroup = keychainGroupId > 0 && LCContainer.isKeychainGroupIdUnique(keychainGroupId, forFolderName: folder)
                try fm.removeItem(at: folderURL)
                LCUtils.removeAppKeychain(dataUUID: folder, keychainGroupId: keychainGroupId, wipeEntireGroup: wipeEntireGroup)
                LCSharedUtils.removeWebKitDataStore(forContainerUUID: folder)
                let tmpSubdir = fm.temporaryDirectory.appendingPathComponent(folder, isDirectory: true)
                if fm.fileExists(atPath: tmpSubdir.path) {
                    try? fm.removeItem(at: tmpSubdir)
                }
                sharedModel.appDataFolderNames.removeAll(where: { s in
                    return s == folder
                })
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
        
    }
    
    func removeKeyChain() async {
        guard let result = await keyChainRemovalAlert.open(), result else {
            return
        }

        do {
            try await Self.wipeGuestKeychain()
            successInfo = "lc.settings.cleanKeychainComplete".loc
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    static func wipeGuestKeychain() async throws {
        guard let teamId = LCSharedUtils.teamIdentifier(), !teamId.isEmpty else {
            throw "Missing Team Identifier; unable to scope guest keychain cleanup."
        }
        let groupCount = SharedModel.keychainAccessGroupCount
        try await lcRunOffMain {
            let guestAccessGroups = ["\(teamId).com.kdt.livecontainer.shared"]
                + (1..<groupCount).map { "\(teamId).com.kdt.livecontainer.shared.\($0)" }

            for group in guestAccessGroups {
                for secClass in [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassCertificate, kSecClassKey, kSecClassIdentity] {
                    let status = SecItemDelete([
                        kSecClass: secClass,
                        kSecAttrAccessGroup: group,
                        kSecAttrSynchronizable: kSecAttrSynchronizableAny
                    ] as CFDictionary)
                    if status != errSecSuccess && status != errSecItemNotFound {
                        throw status.description
                    }
                }
            }
        }
    }

    func clearTemporaryFiles() async {
        guard let result = await tmpRemovalAlert.open(), result else {
            return
        }

        let fm = FileManager.default
        let tmpDirectory = fm.temporaryDirectory

        do {
            let tmpItems = try fm.contentsOfDirectory(at: tmpDirectory, includingPropertiesForKeys: nil)

            if tmpItems.isEmpty {
                successInfo = "lc.settings.noTmpToClean".loc
                successShow = true
                return
            }

            for item in tmpItems {
                try fm.removeItem(at: item)
            }

            successInfo = "lc.settings.cleanTmpComplete".loc
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    func clearCacheFiles() async {
        guard let result = await cacheRemovalAlert.open(), result else {
            return
        }

        let fm = FileManager.default

        var allApps = sharedModel.apps + sharedModel.hiddenApps
        if UserDefaults.sideStoreExist() {
            allApps.append(LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared))
        }
        
        var cleanedCount = 0

        do {
            for app in allApps {
                for container in app.uiContainers {
                    let containerPath = container.containerURL
                    let guestCachePath = containerPath.appendingPathComponent("Library/Caches")
                    
                    if fm.fileExists(atPath: guestCachePath.path) {
                        let cacheItems = try fm.contentsOfDirectory(at: guestCachePath, includingPropertiesForKeys: nil)
                        for item in cacheItems {
                            try fm.removeItem(at: item)
                        }
                        cleanedCount += 1
                    }
                }
            }
            if let lcCaches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
                fm.fileExists(atPath: lcCaches.path) {
                let cacheItems = try fm.contentsOfDirectory(at: lcCaches, includingPropertiesForKeys: nil)
                for item in cacheItems {
                    try fm.removeItem(at: item)
                }
                cleanedCount += 1
            }

            if cleanedCount == 0 {
                successInfo = "lc.settings.noCacheToClean".loc
            } else {
                successInfo = "lc.settings.cleanCacheComplete".loc
            }
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }


    func moveDanglingFolders() async {
        do {
            let moved = try await Self.performMoveDanglingFolders(sharedModel: sharedModel)
            successInfo = "lc.settings.moveDanglingFolderComplete %lld %lld".localizeWithFormat(moved.dataFolders, moved.tweakFolders)
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    static func performMoveDanglingFolders(sharedModel: SharedModel) async throws -> (dataFolders: Int, tweakFolders: Int) {
        var appDataFoldersInUse: Set<String> = []
        var tweakFoldersInUse: Set<String> = []
        for app in sharedModel.apps + sharedModel.hiddenApps where app.appInfo.isShared {
            for container in app.appInfo.containers {
                appDataFoldersInUse.insert(container.folderName)
            }
            if let folder = app.appInfo.tweakFolder {
                tweakFoldersInUse.insert(folder)
            }
        }

        let inUseData = appDataFoldersInUse
        let inUseTweaks = tweakFoldersInUse
        return try await lcRunOffMain {
            let fm = FileManager()
            var movedDataFolderCount = 0
            if fm.fileExists(atPath: LCPath.lcGroupDataPath.path) {
                try fm.createDirectory(at: LCPath.dataPath, withIntermediateDirectories: true)
                let sharedDataFolders = try fm.contentsOfDirectory(atPath: LCPath.lcGroupDataPath.path)
                for sharedDataFolder in sharedDataFolders where !inUseData.contains(sharedDataFolder) {
                    try fm.moveItem(
                        at: LCPath.lcGroupDataPath.appendingPathComponent(sharedDataFolder),
                        to: LCPath.dataPath.appendingPathComponent(sharedDataFolder)
                    )
                    movedDataFolderCount += 1
                }
            }

            var movedTweakFolderCount = 0
            if fm.fileExists(atPath: LCPath.lcGroupTweakPath.path) {
                try fm.createDirectory(at: LCPath.tweakPath, withIntermediateDirectories: true)
                let sharedTweakFolders = try fm.contentsOfDirectory(atPath: LCPath.lcGroupTweakPath.path)
                for tweakFolder in sharedTweakFolders where !inUseTweaks.contains(tweakFolder) && tweakFolder != "TweakLoader.dylib" {
                    try fm.moveItem(
                        at: LCPath.lcGroupTweakPath.appendingPathComponent(tweakFolder),
                        to: LCPath.tweakPath.appendingPathComponent(tweakFolder)
                    )
                    movedTweakFolderCount += 1
                }
            }
            return (movedDataFolderCount, movedTweakFolderCount)
        }
    }
    
    func moveAppGroupFolderFromAppGroupToPrivate() {
        do {
            _ = try Self.performMoveAppGroupFolderSync(toShared: false)
            successInfo = "lc.settings.appGroup.moveSuccess".loc
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    func moveAppGroupFolderFromPrivateToAppGroup() {
        do {
            _ = try Self.performMoveAppGroupFolderSync(toShared: true)
            successInfo = "lc.settings.appGroup.moveSuccess".loc
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    nonisolated static func performMoveAppGroupFolderSync(toShared: Bool) throws -> Int {
        let fm = FileManager()
        if !fm.fileExists(atPath: LCPath.appGroupPath.path) {
            try fm.createDirectory(atPath: LCPath.appGroupPath.path, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: LCPath.lcGroupAppGroupPath.path) {
            try fm.createDirectory(atPath: LCPath.lcGroupAppGroupPath.path, withIntermediateDirectories: true)
        }

        let sourceDir = toShared ? LCPath.appGroupPath : LCPath.lcGroupAppGroupPath
        let destDir = toShared ? LCPath.lcGroupAppGroupPath : LCPath.appGroupPath
        let sourceContents = try fm.contentsOfDirectory(at: sourceDir, includingPropertiesForKeys: nil)
        let destContents = try fm.contentsOfDirectory(at: destDir, includingPropertiesForKeys: nil)
        if !destContents.isEmpty {
            throw (toShared ? "lc.settings.appGroupExist Shared".loc : "lc.settings.appGroupExistPrivate".loc)
        }
        for file in sourceContents {
            try fm.moveItem(at: file, to: destDir.appendingPathComponent(file.lastPathComponent))
        }
        return sourceContents.count
    }
    
    func copy(text: String) {
        UIPasteboard.general.string = text
    }
    
    func openInFilza(path: URL) {
        let launchURLStr = "filza://view\(path.path)/."
        Task {
            do {
                try await sharedModel.apps.first(where: { app in
                    return app.appInfo.bundleIdentifier() == "com.tigisoftware.Filza"
                })?.runApp(urlStr: launchURLStr)
            } catch {
                successInfo = error.localizedDescription
                successShow = true
            }
        }
    }
    
    func clearIconCache() async {
        for app in sharedModel.apps {
            app.appInfo.clearIconCache()
        }
    }

}
