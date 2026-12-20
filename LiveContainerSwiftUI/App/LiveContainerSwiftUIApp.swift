//
//  LiveContainerSwiftUIApp.swift
//  LiveContainer
//
//  Created by s s on 2025/5/16.
//
import SwiftUI

@main
struct LiveContainerSwiftUIApp : SwiftUI.App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    init() {
        LCSharedUtils.migrateCertificateToHostKeychainIfNeeded()
        let fm = FileManager()
        Self.migrateLegacyTweaksToModulesIfNeeded(fileManager: fm)
        var tempApps: [LCAppModel] = []
        var tempArm32EmuApps: [LCAppModel] = []
        var tempHiddenApps: [LCAppModel] = []
        var tempURLSchemes: Set<String>? = DataManager.shared.model.multiLCStatus != 2 ? Set() : nil

        do {
            // load apps
            try fm.createDirectory(at: LCPath.bundlePath, withIntermediateDirectories: true)
            let appDirs = try fm.contentsOfDirectory(atPath: LCPath.bundlePath.path)
            for appDir in appDirs {
                if !appDir.hasSuffix(".app") {
                    continue
                }
                guard let newApp = LCAppInfo(bundlePath: "\(LCPath.bundlePath.path)/\(appDir)") else {
                    continue
                }
                newApp.relativeBundlePath = appDir
                newApp.isShared = false
                let model = LCAppModel(appInfo: newApp)
                if newApp.isHidden {
                    tempHiddenApps.append(model)
                } else {
                    tempApps.append(model)
                    tempURLSchemes?.formUnion((newApp.urlSchemes() as? [String]) ?? [])
                }
                if newApp.is32bitEmulator {
                    tempArm32EmuApps.append(model)
                }
            }
            if LCPath.lcGroupDocPath != LCPath.docPath {
                try fm.createDirectory(at: LCPath.lcGroupBundlePath, withIntermediateDirectories: true)
                let appDirsShared = try fm.contentsOfDirectory(atPath: LCPath.lcGroupBundlePath.path)
                for appDir in appDirsShared {
                    if !appDir.hasSuffix(".app") {
                        continue
                    }
                    guard let newApp = LCAppInfo(bundlePath: "\(LCPath.lcGroupBundlePath.path)/\(appDir)") else {
                        continue
                    }
                    newApp.relativeBundlePath = appDir
                    newApp.isShared = true
                    let model = LCAppModel(appInfo: newApp)
                    if newApp.isHidden {
                        tempHiddenApps.append(model)
                    } else {
                        tempApps.append(model)
                        tempURLSchemes?.formUnion((newApp.urlSchemes() as? [String]) ?? [])
                    }
                    if newApp.is32bitEmulator {
                        tempArm32EmuApps.append(model)
                    }
                }
            }
        } catch {
            NSLog("[LC] error:\(error)")
        }

        DataManager.shared.model.apps = tempApps
        DataManager.shared.model.arm32EmuApps = tempArm32EmuApps
        DataManager.shared.model.hiddenApps = tempHiddenApps
        LCLaunchCatalogSync.sync(apps: tempApps, hiddenApps: tempHiddenApps)
        if let tempURLSchemes {
            UserDefaults.lcShared().set(Array(tempURLSchemes), forKey: "LCGuestURLSchemes")
        }

        let dataPath = LCPath.dataPath
        let modulePath = LCPath.modulePath
        Task.detached(priority: .utility) {
            let bgFM = FileManager()
            cleanupStaleExportArtifacts(fileManager: bgFM)
            let (dataFolderNames, moduleFolderNames) = Self.scanDataAndModuleFolders(
                fileManager: bgFM,
                dataPath: dataPath,
                modulePath: modulePath
            )
            await MainActor.run {
                DataManager.shared.model.appDataFolderNames = dataFolderNames
                DataManager.shared.model.moduleFolderNames = moduleFolderNames
            }
        }
    }

    private nonisolated static func migrateLegacyTweaksToModulesIfNeeded(fileManager fm: FileManager) {
        let docRoots: [URL] = {
            if LCPath.lcGroupDocPath.standardizedFileURL == LCPath.docPath.standardizedFileURL {
                return [LCPath.docPath]
            }
            return [LCPath.docPath, LCPath.lcGroupDocPath]
        }()

        for root in docRoots {
            let legacyTweaksDir = root.appendingPathComponent("Tweaks", isDirectory: true)
            let modulesDir = root.appendingPathComponent("Modules", isDirectory: true)

            if fm.fileExists(atPath: legacyTweaksDir.path) {
                if !fm.fileExists(atPath: modulesDir.path) {
                    do {
                        try fm.moveItem(at: legacyTweaksDir, to: modulesDir)
                    } catch {
                        NSLog("[LC] Failed to move Tweaks to Modules at \(root.path): \(error)")
                    }
                } else {
                    let legacyItems = (try? fm.contentsOfDirectory(
                        at: legacyTweaksDir,
                        includingPropertiesForKeys: nil,
                        options: []
                    )) ?? []
                    for itemURL in legacyItems {
                        let name = itemURL.lastPathComponent
                        if name.lowercased() == "tweakloader.dylib" {
                            try? fm.removeItem(at: itemURL)
                            continue
                        }
                        let destURL = modulesDir.appendingPathComponent(name)
                        if !fm.fileExists(atPath: destURL.path) {
                            try? fm.moveItem(at: itemURL, to: destURL)
                        }
                    }
                    let remaining = (try? fm.contentsOfDirectory(atPath: legacyTweaksDir.path)) ?? []
                    if remaining.isEmpty {
                        try? fm.removeItem(at: legacyTweaksDir)
                    }
                }
            }

            // Delete stale TweakLoader.dylib symlink/file inside Modules/ if present.
            let staleTweakLoader = modulesDir.appendingPathComponent("TweakLoader.dylib")
            if (try? fm.attributesOfItem(atPath: staleTweakLoader.path)) != nil {
                try? fm.removeItem(at: staleTweakLoader)
            }
        }

        for defaults in [UserDefaults.standard, LCUtils.appGroupUserDefault] {
            if defaults.object(forKey: "LCLoadModulesToSelf") == nil,
               let legacyValue = defaults.object(forKey: "LCLoadTweaksToSelf") {
                defaults.set(legacyValue, forKey: "LCLoadModulesToSelf")
            }
        }
    }

    private nonisolated static func scanDataAndModuleFolders(
        fileManager fm: FileManager,
        dataPath: URL,
        modulePath: URL
    ) -> ([String], [String]) {
        var tempAppDataFolderNames: [String] = []
        var tempModuleFolderNames: [String] = []
        do {
            try fm.createDirectory(at: dataPath, withIntermediateDirectories: true)
            let dataDirs = try fm.contentsOfDirectory(atPath: dataPath.path)
            for dataDir in dataDirs {
                let dataDirUrl = dataPath.appendingPathComponent(dataDir)
                if !dataDirUrl.hasDirectoryPath {
                    continue
                }
                tempAppDataFolderNames.append(dataDir)
            }

            try fm.createDirectory(at: modulePath, withIntermediateDirectories: true)
            let moduleDirs = try fm.contentsOfDirectory(atPath: modulePath.path)
            for moduleDir in moduleDirs {
                let moduleDirUrl = modulePath.appendingPathComponent(moduleDir)
                if !moduleDirUrl.hasDirectoryPath {
                    continue
                }
                let folderName = moduleDir.hasSuffix(".disabled") ? String(moduleDir.dropLast(".disabled".count)) : moduleDir
                let lowerName = folderName.lowercased()
                if lowerName.hasSuffix(".framework") || lowerName.hasSuffix(".bundle") {
                    continue
                }
                tempModuleFolderNames.append(folderName)
            }
        } catch {
            NSLog("[LC] error:\(error)")
        }
        return (tempAppDataFolderNames, tempModuleFolderNames)
    }
    
    var body: some Scene {
        WindowGroup(id: "Main") {
            LCTabView()
                .scrollEdgeEffectStyle(.soft, for: .top)
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .environmentObject(DataManager.shared.model)
                .environmentObject(LCAppSortManager.shared)
                .environmentObject(LCDownloadManager.shared)
                .environmentObject(AltStoreSourcesViewModel.shared)
        }
        
        WindowGroup(id: "appView", for: String.self) { $id in
            if let id {
                MultitaskAppWindow(id: id)
            }
        }
    }
    
}

private nonisolated func cleanupStaleExportArtifacts(fileManager: FileManager) {
    let exportDirectoryURL = fileManager.temporaryDirectory.appendingPathComponent("LCExports", isDirectory: true)
    if fileManager.fileExists(atPath: exportDirectoryURL.path) {
        try? fileManager.removeItem(at: exportDirectoryURL)
    }
    LCPackageStagingManager.cleanupStaleStagingDirectories(fileManager: fileManager)
    LCModuleArchiveUnpacker.cleanupStaleStagingDirectories(fileManager: fileManager)
    LCDownloadManager.cleanupOrphanedDownloads(fileManager: fileManager)

    // Legacy staging folders used during export and install creation.
    let legacyPrefixes = [
        "LCAppExport-", "LCDataExport-", "LCBinaryExport-", "LCInstall-",
        "LCModuleImport-", "LCModuleDL-", "LCModuleProbe-", "LCModuleWork-",
        "LCTweakImport-", "LCTweakDL-", "LCTweakProbe-", "LCTweakWork-"
    ]
    let tempRoot = fileManager.temporaryDirectory
    guard let tempItems = try? fileManager.contentsOfDirectory(
        at: tempRoot,
        includingPropertiesForKeys: [.isDirectoryKey],
        options: [.skipsHiddenFiles]
    ) else {
        return
    }

    for itemURL in tempItems {
        let name = itemURL.lastPathComponent
        if legacyPrefixes.contains(where: { name.hasPrefix($0) }) {
            try? fileManager.removeItem(at: itemURL)
        }
    }
}
