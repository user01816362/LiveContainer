//
//  LCDataManagementView.swift
//  LiveContainer
//
//  Created by s s on 2025/4/18.
//

import SwiftUI

struct LCFolderPath: Sendable {
    var path: URL
    var desc: String
}

struct LCDataManagementView: View {
    @State private var folderPaths: [LCFolderPath] = [
        LCFolderPath(path: LCPath.docPath, desc: "Private Container"),
        LCFolderPath(path: LCPath.lcGroupDocPath, desc: "App Group Container"),
        LCFolderPath(path: Bundle.main.bundleURL, desc: "LiveContainer Bundle")
    ]
    @State private var filzaInstalled = false
    @State private var appeared = false

    @StateObject private var appFolderRemovalAlert = YesNoHelper()
    @State private var folderRemoveCount = 0

    @StateObject private var keyChainRemovalAlert = YesNoHelper()

    @State private var reclaimableBytes: Int64?
    @State private var isEstimatingReclaimable = false
    @State private var isCleaning = false
    @State private var showDeepCleanSheet = false

    @State private var errorShow = false
    @State private var errorInfo = ""
    @State private var successShow = false
    @State private var successInfo = ""
    @State private var browsedExplorerRoot: LCFileExplorerRoot?

    @EnvironmentObject private var sharedModel: SharedModel

    var body: some View {
        Form {
            Section {
                Button {
                    Task { await runSafeClean() }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Clean Cache & Temp", systemImage: "eraser.line.dashed")
                            if let reclaimableBytes {
                                Text("Reclaimable: \(LCAppStorageSizeStore.formatBytes(reclaimableBytes))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if isEstimatingReclaimable {
                                Text("Estimating reclaimable cache & temp…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("Safely clears non-running app caches, temp files, and snapshots.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        if isCleaning {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(isCleaning)

                Button {
                    showDeepCleanSheet = true
                } label: {
                    HStack {
                        Label("Deep Clean…", systemImage: "slider.horizontal.3")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .disabled(isCleaning)
            } header: {
                Text("Cache & Temporary Storage")
            } footer: {
                Text("Safe cleanup preserves logins, cookies, active downloads, Studio module caches, and running containers. Use Deep Clean to rebuild icon caches or clear WebKit site data.")
            }

            if sharedModel.multiLCStatus != 2 {
                Section("Containers & App Groups") {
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
                    Button(role: .destructive) {
                        Task { await cleanUpUnusedFolders() }
                    } label: {
                        Text("lc.settings.cleanDataFolder".loc)
                    }
                }
            }

            Section("Built-In File Explorer") {
                ForEach(folderPaths, id: \.desc) { path in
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

            Section {
                Button(role: .destructive) {
                    Task { await removeKeyChain() }
                } label: {
                    Label("lc.settings.cleanKeychain".loc, systemImage: "key.slash")
                }
            } header: {
                Text("Danger Zone")
            } footer: {
                Text("lc.settings.cleanKeychainDesc".loc)
            }
        }
        .navigationTitle("lc.settings.dataManagement".loc)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(item: $browsedExplorerRoot) { root in
            LCFileExplorerView(root: root)
        }
        .sheet(isPresented: $showDeepCleanSheet) {
            LCDeepCleanSheet { summary in
                successInfo = lcFormatCleanSummary(summary)
                successShow = true
                await refreshReclaimableEstimate()
            }
            .environmentObject(sharedModel)
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
        } message: {
            Text(errorInfo)
        }
        .alert("lc.common.success".loc, isPresented: $successShow) {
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
        .onAppear {
            onAppearFunc()
        }
        .task {
            await refreshReclaimableEstimate()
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

    private func refreshReclaimableEstimate() async {
        guard !isEstimatingReclaimable else { return }
        isEstimatingReclaimable = true
        defer { isEstimatingReclaimable = false }
        reclaimableBytes = await LCCacheCleaner.estimateGlobalReclaimableBytes(sharedModel: sharedModel)
    }

    private func runSafeClean() async {
        guard !isCleaning else { return }
        isCleaning = true
        defer { isCleaning = false }

        let summary = await LCCacheCleaner.cleanAllSafe(sharedModel: sharedModel)
        successInfo = lcFormatCleanSummary(summary)
        successShow = true
        await refreshReclaimableEstimate()
    }

    func cleanUpUnusedFolders() async {
        var folderNameToAppDict: [String: LCAppModel] = [:]
        for app in sharedModel.apps {
            for container in app.appInfo.containers {
                folderNameToAppDict[container.folderName] = app
            }
        }
        for app in sharedModel.hiddenApps {
            for container in app.appInfo.containers {
                folderNameToAppDict[container.folderName] = app
            }
        }

        var foldersToDelete: [String] = []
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
            LCAppStorageSizeStore.shared.invalidateAllData()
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

    func moveDanglingFolders() async {
        do {
            let moved = try await Self.performMoveDanglingFolders(sharedModel: sharedModel)
            successInfo = "lc.settings.moveDanglingFolderComplete %lld %lld".localizeWithFormat(moved.dataFolders, moved.moduleFolders)
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    static func performMoveDanglingFolders(sharedModel: SharedModel) async throws -> (dataFolders: Int, moduleFolders: Int) {
        var appDataFoldersInUse: Set<String> = []
        var moduleFoldersInUse: Set<String> = []
        for app in sharedModel.apps + sharedModel.hiddenApps where app.appInfo.isShared {
            for container in app.appInfo.containers {
                appDataFoldersInUse.insert(container.folderName)
            }
            if let folder = app.appInfo.moduleFolder {
                moduleFoldersInUse.insert(folder)
            }
        }

        let inUseData = appDataFoldersInUse
        let inUseModules = moduleFoldersInUse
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

            var movedModuleFolderCount = 0
            if fm.fileExists(atPath: LCPath.lcGroupModulePath.path) {
                try fm.createDirectory(at: LCPath.modulePath, withIntermediateDirectories: true)
                let sharedModuleFolders = try fm.contentsOfDirectory(atPath: LCPath.lcGroupModulePath.path)
                for moduleFolder in sharedModuleFolders where !inUseModules.contains(moduleFolder)
                    && moduleFolder != "ModuleLoader.dylib"
                    && moduleFolder != "TweakLoader.dylib" {
                    try fm.moveItem(
                        at: LCPath.lcGroupModulePath.appendingPathComponent(moduleFolder),
                        to: LCPath.modulePath.appendingPathComponent(moduleFolder)
                    )
                    movedModuleFolderCount += 1
                }
            }
            return (movedDataFolderCount, movedModuleFolderCount)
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
                errorInfo = error.localizedDescription
                errorShow = true
            }
        }
    }
}
