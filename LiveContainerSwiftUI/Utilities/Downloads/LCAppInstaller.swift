//
//  LCAppInstaller.swift
//  LiveContainerSwiftUI
//
//  Serialized IPA staging, signing, installation, and container data restoration.
//

import Foundation
import UIKit

@MainActor
private final class InstallProgressRelay {
    let handler: (@MainActor (Double, String) -> Void)?
    init(_ handler: (@MainActor (Double, String) -> Void)?) {
        self.handler = handler
    }
}

@MainActor
final class LCAppInstaller {
    private static var installLockQueue: [CheckedContinuation<Void, Never>] = []
    private static var isInstallingSerial = false

    private nonisolated static let minimumUnknownDiskSpaceBytes: Int64 = 150 * 1024 * 1024
    private nonisolated static let minimumKnownDiskSpaceBytes: Int64 = 100 * 1024 * 1024

    nonisolated static func requiredDiskSpaceBytes(forExpectedSize expectedBytes: Int64?) -> Int64 {
        if let expectedBytes, expectedBytes > 0 {
            let scaled = Int64(Double(expectedBytes) * 2.5)
            return max(minimumKnownDiskSpaceBytes, scaled)
        }
        return minimumUnknownDiskSpaceBytes
    }

    nonisolated static func checkAvailableDiskSpace(
        expectedBytes: Int64?,
        at directoryURL: URL = LCPath.bundlePath
    ) throws {
        let required = requiredDiskSpaceBytes(forExpectedSize: expectedBytes)
        let probeURL: URL = FileManager.default.fileExists(atPath: directoryURL.path)
            ? directoryURL
            : FileManager.default.temporaryDirectory
        let values = try? probeURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])
        let available: Int64? = values?.volumeAvailableCapacityForImportantUsage
            ?? values?.volumeAvailableCapacity.map(Int64.init)
        guard let available else {
            return
        }
        if available < required {
            let reqStr = ByteCountFormatter.string(fromByteCount: required, countStyle: .file)
            let availStr = ByteCountFormatter.string(fromByteCount: available, countStyle: .file)
            throw "Not enough storage space. Required: \(reqStr), Available: \(availStr)."
        }
    }

    private static func acquireSerialInstallSlot() async {
        if !isInstallingSerial {
            isInstallingSerial = true
            return
        }
        await withCheckedContinuation { continuation in
            installLockQueue.append(continuation)
        }
    }

    private static func releaseSerialInstallSlot() {
        if !installLockQueue.isEmpty {
            let next = installLockQueue.removeFirst()
            next.resume()
        } else {
            isInstallingSerial = false
        }
    }

    static func stageIPA(
        at ipaFileURL: URL,
        sourceIPAURLToDeleteOnFinish: URL? = nil,
        progressHandler: (@MainActor (Double, String) -> Void)? = nil
    ) async throws -> LCPackageStagingSession {
        await acquireSerialInstallSlot()
        defer { releaseSerialInstallSlot() }

        let archiveBytes = (try? ipaFileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        try checkAvailableDiskSpace(expectedBytes: archiveBytes, at: LCPath.bundlePath)

        let installProgress = Progress.discreteProgress(totalUnitCount: 100)
        let decompressProgress = Progress.discreteProgress(totalUnitCount: 100)
        installProgress.addChild(decompressProgress, withPendingUnitCount: 100)

        let bgTaskGuard = LCBackgroundTaskGuard(name: "LCAppStageIPA") {
            installProgress.cancel()
            decompressProgress.cancel()
        }
        defer { bgTaskGuard.end() }

        let fm = FileManager.default
        let stagingDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)

        do {
            let relay = InstallProgressRelay(progressHandler)
            let observer = installProgress.observe(\.fractionCompleted) { p, _ in
                let fraction = p.fractionCompleted * 0.70
                Task { @MainActor in
                    relay.handler?(fraction, "Unpacking…")
                }
            }
            defer { observer.invalidate() }

            progressHandler?(0.02, "Unpacking…")
            let ipaPath = ipaFileURL.path
            let destPath = stagingDir.path
            let extractError = await Task.detached(priority: .userInitiated) {
                LCExtractArchiveAtPath(ipaPath, destPath, .normalizePermissions, decompressProgress)
            }.value
            if let extractError {
                if extractError.hasPrefix("Failed to open archive:") || extractError.localizedCaseInsensitiveContains("Unrecognized archive format") {
                    throw "lc.appList.urlFileIsNotIpaError".loc
                }
                throw extractError
            }

            let (stagedBundleURL, importedDataURL) = try await lcRunOffMain { () throws -> (URL, URL?) in
                let localFM = FileManager.default
                let archiveRootDir: URL
                let directPayload = stagingDir.appendingPathComponent("Payload", isDirectory: true)
                if localFM.fileExists(atPath: directPayload.path) {
                    archiveRootDir = stagingDir
                } else {
                    // Defensive fallback: rescue legacy single-wrapper archives if Payload/ sits one level down
                    let topItems = (try? localFM.contentsOfDirectory(
                        at: stagingDir,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    )) ?? []
                    let wrapperCandidates = topItems.filter { item in
                        item.lastPathComponent != "__MACOSX"
                            && ((try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)
                            && localFM.fileExists(atPath: item.appendingPathComponent("Payload", isDirectory: true).path)
                    }
                    guard wrapperCandidates.count == 1, let rescuedRoot = wrapperCandidates.first else {
                        throw "lc.appList.bundleNotFondError".loc
                    }
                    archiveRootDir = rescuedRoot
                }

                let payloadPath = archiveRootDir.appendingPathComponent("Payload", isDirectory: true)
                let payloadItems = try localFM.contentsOfDirectory(
                    at: payloadPath,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: []
                )
                guard let bundleItem = payloadItems.first(where: { item in
                    let name = item.lastPathComponent
                    let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    return !name.hasPrefix("._")
                        && name.hasSuffix(".app")
                        && values?.isDirectory == true
                        && values?.isSymbolicLink != true
                }) else {
                    throw "lc.appList.bundleNotFondError".loc
                }

                // Extract sibling LCContainerData (or legacy LCUserData) OUT of the bundle BEFORE
                // signing so user data is never included as an app bundle resource.
                var resolvedImportedDataURL: URL? = nil
                let siblingDataURL = archiveRootDir.appendingPathComponent("LCContainerData", isDirectory: true)
                let siblingValues = try? siblingDataURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if siblingValues?.isDirectory == true && siblingValues?.isSymbolicLink != true {
                    resolvedImportedDataURL = siblingDataURL
                } else {
                    let legacyUserDataURL = bundleItem.appendingPathComponent("LCUserData", isDirectory: true)
                    let legacyValues = try? legacyUserDataURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if legacyValues?.isDirectory == true && legacyValues?.isSymbolicLink != true {
                        let relocatedURL = stagingDir.appendingPathComponent("LCImportedLegacyData-\(UUID().uuidString)", isDirectory: true)
                        try localFM.moveItem(at: legacyUserDataURL, to: relocatedURL)
                        resolvedImportedDataURL = relocatedURL
                    }
                }

                // Strip any leaked LiveContainer metadata/icon caches and restore original bundle ID before LCAppInfo reads it.
                try lcSanitizeStagedAppBundle(at: bundleItem, unpatchExecutables: false, fileManager: localFM)
                return (bundleItem, resolvedImportedDataURL)
            }

            return LCPackageStagingSession(
                mode: .preInstall,
                stagingRootURL: stagingDir,
                stagedAppURL: stagedBundleURL,
                importedDataURL: importedDataURL,
                sourceIPAURLToDelete: sourceIPAURLToDeleteOnFinish
            )
        } catch {
            LCPackageStagingManager.unregisterActiveSession(stagingDir.lastPathComponent)
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    static func installIPA(
        at ipaFileURL: URL,
        sourceURL: String? = nil,
        sourceVersion: String? = nil,
        sourceBuildVersion: String? = nil,
        preferredTargetRelativePath: String? = nil,
        ignoreUpdateKeyAfterInstall: String? = nil,
        chooseAppToReplace: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)? = nil,
        progressHandler: (@MainActor (Double, String) -> Void)? = nil
    ) async throws -> LCAppInstallOutcome {
        let session = try await stageIPA(at: ipaFileURL, sourceIPAURLToDeleteOnFinish: nil, progressHandler: progressHandler)
        defer { session.cleanup(deleteSourceIPA: false) }
        return try await finalizeStagedInstall(
            session: session,
            sourceURL: sourceURL,
            sourceVersion: sourceVersion,
            sourceBuildVersion: sourceBuildVersion,
            preferredTargetRelativePath: preferredTargetRelativePath,
            ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall,
            chooseAppToReplace: chooseAppToReplace,
            progressHandler: progressHandler
        )
    }

    static func installCompiledAppBundle(
        at appBundleURL: URL,
        replacingBundleId: String? = nil,
        allowReplaceExisting: Bool = true,
        progressHandler: (@MainActor (Double, String) -> Void)? = nil
    ) async throws -> LCAppModel {
        try checkAvailableDiskSpace(expectedBytes: nil, at: LCPath.bundlePath)
        progressHandler?(0.05, "Staging app bundle…")
        let sourceBundleURL = appBundleURL

        let session: LCPackageStagingSession = try await lcRunOffMain {
            let fm = FileManager.default
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: sourceBundleURL.path, isDirectory: &isDir), isDir.boolValue else {
                throw "Compiled app bundle not found at \(sourceBundleURL.lastPathComponent)."
            }
            let values = try? sourceBundleURL.resourceValues(forKeys: [.isSymbolicLinkKey])
            guard values?.isSymbolicLink != true else {
                throw "Compiled app bundle cannot be a symbolic link."
            }
            let infoPlistURL = sourceBundleURL.appendingPathComponent("Info.plist")
            guard fm.fileExists(atPath: infoPlistURL.path) else {
                throw "lc.appList.infoPlistCannotReadError".loc
            }

            let stagingDir = try LCPackageStagingManager.makeSessionDirectory(fileManager: fm)
            do {
                let rawName = sourceBundleURL.lastPathComponent
                let baseName = rawName.hasSuffix(".app") ? rawName : "\(LCPackageStagingManager.sanitizedStem(rawName)).app"
                let stagedAppURL = stagingDir.appendingPathComponent(baseName, isDirectory: true)
                try fm.copyItem(at: sourceBundleURL, to: stagedAppURL)

                if let execURL = LCBoundedFileReader.resolveMachOExecutableURL(for: stagedAppURL) {
                    try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)
                }

                try lcSanitizeStagedAppBundle(at: stagedAppURL, unpatchExecutables: false, fileManager: fm)

                return LCPackageStagingSession(
                    mode: .preInstall,
                    stagingRootURL: stagingDir,
                    stagedAppURL: stagedAppURL,
                    importedDataURL: nil,
                    sourceIPAURLToDelete: nil
                )
            } catch {
                LCPackageStagingManager.unregisterActiveSession(stagingDir.lastPathComponent)
                try? fm.removeItem(at: stagingDir)
                throw error
            }
        }
        defer { session.cleanup(deleteSourceIPA: false) }

        progressHandler?(0.45, "Installing…")

        var preferredTargetRelativePath: String? = nil
        if allowReplaceExisting, let replacingBundleId, !replacingBundleId.isEmpty {
            let sharedModel = DataManager.shared.model
            let allInstalled = sharedModel.apps + sharedModel.hiddenApps
            if let existing = allInstalled.first(where: { $0.appInfo.bundleIdentifier() == replacingBundleId }) {
                preferredTargetRelativePath = existing.appInfo.relativeBundlePath
            }
        }

        let chooseAppToReplace: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)?
        if allowReplaceExisting {
            chooseAppToReplace = nil
        } else {
            chooseAppToReplace = { @MainActor options in
                options.first(where: { !$0.isReplace })
            }
        }

        let outcome = try await finalizeStagedInstall(
            session: session,
            preferredTargetRelativePath: preferredTargetRelativePath,
            chooseAppToReplace: chooseAppToReplace,
            progressHandler: progressHandler
        )
        guard let installedApp = outcome.installedApp else {
            throw outcome.warningMessage ?? "Failed to install compiled app bundle."
        }
        return installedApp
    }

    static func finalizeStagedInstall(
        session: LCPackageStagingSession,
        sourceURL: String? = nil,
        sourceVersion: String? = nil,
        sourceBuildVersion: String? = nil,
        preferredTargetRelativePath: String? = nil,
        ignoreUpdateKeyAfterInstall: String? = nil,
        chooseAppToReplace: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)? = nil,
        progressHandler: (@MainActor (Double, String) -> Void)? = nil
    ) async throws -> LCAppInstallOutcome {
        await acquireSerialInstallSlot()
        defer { releaseSerialInstallSlot() }

        let installProgress = Progress.discreteProgress(totalUnitCount: 100)
        let bgTaskGuard = LCBackgroundTaskGuard(name: "LCAppInstall") {
            installProgress.cancel()
        }
        defer { bgTaskGuard.end() }

        let fm = FileManager.default
        let stagedBundleURL = session.stagedAppURL
        let importedDataURL = session.importedDataURL
        let relay = InstallProgressRelay(progressHandler)
        let observer = installProgress.observe(\.fractionCompleted) { p, _ in
            let fraction = 0.75 + p.fractionCompleted * 0.20
            Task { @MainActor in
                relay.handler?(fraction, "Signing…")
            }
        }
        defer { observer.invalidate() }

        guard let stagedAppInfo = LCAppInfo(bundlePath: stagedBundleURL.path) else {
            throw "lc.appList.infoPlistCannotReadError".loc
        }

        let bundleId = stagedAppInfo.bundleIdentifier() ?? "Unknown"
        let incomingMarketing = sourceVersion ?? stagedAppInfo.shortVersion() ?? stagedAppInfo.version() ?? ""
        let incomingBuild = sourceBuildVersion ?? stagedAppInfo.buildVersion()
        let incomingDisplayVersion: String? = incomingMarketing.isEmpty
            ? nil
            : LCVersionComparator.formatDisplayVersion(version: incomingMarketing, build: incomingBuild)

        let sharedModel = DataManager.shared.model
        let allInstalled = sharedModel.apps + sharedModel.hiddenApps
        var appRelativePath = "\(bundleId.sanitizeNonACSII()).app"
        var appToReplace: LCAppModel? = nil
        var isReplace = false

        if let preferredTargetRelativePath,
           let matchedApp = (allInstalled.first { $0.appInfo.relativeBundlePath == preferredTargetRelativePath } ?? allInstalled.first { $0.appInfo.bundleIdentifier() == bundleId }) {
            if matchedApp.uiIsHidden && !sharedModel.isHiddenAppUnlocked {
                guard try await LCUtils.authenticateUser() else {
                    return LCAppInstallOutcome(installedApp: nil, warningMessage: nil)
                }
            }
            appToReplace = matchedApp
            appRelativePath = matchedApp.appInfo.relativeBundlePath ?? appRelativePath
            isReplace = true
        } else {
            var sameBundleIdApps = sharedModel.apps.filter { $0.appInfo.bundleIdentifier() == bundleId }
            if sameBundleIdApps.isEmpty {
                sameBundleIdApps = sharedModel.hiddenApps.filter { $0.appInfo.bundleIdentifier() == bundleId }
                if !sameBundleIdApps.isEmpty && !sharedModel.isHiddenAppUnlocked {
                    guard try await LCUtils.authenticateUser() else {
                        return LCAppInstallOutcome(installedApp: nil, warningMessage: nil)
                    }
                }
            }

            if fm.fileExists(atPath: LCPath.bundlePath.appendingPathComponent(appRelativePath).path) || !sameBundleIdApps.isEmpty {
                let uniqueNewName = "\(bundleId.sanitizeNonACSII())_\(Int(CFAbsoluteTimeGetCurrent())).app"
                if let chooseAppToReplace {
                    var options = [
                        AppReplaceOption(
                            isReplace: false,
                            nameOfFolderToInstall: uniqueNewName,
                            appToReplace: nil,
                            existingVersion: nil,
                            incomingVersion: incomingDisplayVersion,
                            isDowngrade: false
                        )
                    ]
                    for existing in sameBundleIdApps {
                        let existingDisplay = existing.appInfo.lcInstalledDisplayVersion
                        let isDowngrade: Bool
                        if !incomingMarketing.isEmpty {
                            isDowngrade = LCVersionComparator.compare(
                                incomingMarketing,
                                build: incomingBuild,
                                to: existing.appInfo.lcInstalledMarketingVersion,
                                build: existing.appInfo.lcInstalledBuildVersion
                            ) == .orderedAscending
                        } else {
                            isDowngrade = false
                        }
                        options.append(
                            AppReplaceOption(
                                isReplace: true,
                                nameOfFolderToInstall: existing.appInfo.relativeBundlePath ?? uniqueNewName,
                                appToReplace: existing,
                                existingVersion: existingDisplay.isEmpty ? nil : existingDisplay,
                                incomingVersion: incomingDisplayVersion,
                                isDowngrade: isDowngrade
                            )
                        )
                    }
                    guard let chosen = await chooseAppToReplace(options) else {
                        return LCAppInstallOutcome(installedApp: nil, warningMessage: nil)
                    }
                    appToReplace = chosen.appToReplace
                    appRelativePath = chosen.nameOfFolderToInstall
                    isReplace = chosen.isReplace
                } else if let existing = sameBundleIdApps.first {
                    appToReplace = existing
                    appRelativePath = existing.appInfo.relativeBundlePath ?? uniqueNewName
                    isReplace = true
                } else {
                    appRelativePath = uniqueNewName
                }
            }
        }

        // Abort safely before modifying files if any container of the app to replace is actively running.
        if isReplace, let appToReplace {
            if sharedModel.activeDebugApp == appToReplace {
                throw "Cannot replace \(appToReplace.displayName) while Debug Studio is open. Close Debug Studio and retry."
            }
            for container in appToReplace.appInfo.containers {
                if MultitaskManager.isUsing(container: container.folderName) {
                    throw "Cannot replace \(appToReplace.displayName) while it is running in Multitask. Close the app and retry."
                }
                if LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil {
                    throw "Cannot replace \(appToReplace.displayName) while it is running in another LiveContainer."
                }
            }
        }

        // Preserve user configuration BEFORE patching/signing so dontSign, dontInjectModuleLoader, etc. are honored.
        if let appToReplace {
            LCAppModel.copy(fromApp: appToReplace, toAppInfo: stagedAppInfo)
        } else {
            stagedAppInfo.spoofSDKVersion = true
            if LCUtils.appGroupUserDefault.bool(forKey: "LCDontSignApp") {
                stagedAppInfo.dontSign = true
            }
        }

        if let sourceURL, !sourceURL.isEmpty {
            stagedAppInfo.sourceURL = sourceURL
        }
        if sourceURL != nil || sourceVersion != nil {
            stagedAppInfo.installedSourceVersion = sourceVersion ?? stagedAppInfo.shortVersion() ?? stagedAppInfo.version()
            stagedAppInfo.installedSourceBuildVersion = sourceBuildVersion ?? stagedAppInfo.buildVersion()
            stagedAppInfo.ignoredUpdateVersion = ignoreUpdateKeyAfterInstall
        }
        stagedAppInfo.installationDate = Date.now
        stagedAppInfo.save()

        progressHandler?(0.78, "Signing…")
        let (signSuccess, signError) = await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, String?), Never>) in
            stagedAppInfo.patchExecAndSignIfNeed(completionHandler: { success, error in
                continuation.resume(returning: (success, error))
            }, progressHandler: { signProgress in
                installProgress.addChild(signProgress, withPendingUnitCount: 100)
            }, forceSign: false)
        }

        var warningMessage: String? = nil
        if let signError {
            if signSuccess {
                warningMessage = "\("lc.appList.signSuccessWithError".loc)\n\n\(signError)"
            } else {
                warningMessage = signError.loc
            }
        }

        progressHandler?(0.96, "Finalizing…")
        let isSharedTarget = appToReplace?.uiIsShared ?? false
        let baseFolder = isSharedTarget ? LCPath.lcGroupBundlePath : LCPath.bundlePath
        try fm.createDirectory(at: baseFolder, withIntermediateDirectories: true)
        let destinationURL = baseFolder.appendingPathComponent(appRelativePath, isDirectory: true)

        // Stage inside the destination container's itemReplacementDirectory for same-volume
        // atomic swap (cross-container safe for shared apps) with rollback if post-install fails.
        let replacementDir = try fm.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destinationURL,
            create: true
        )
        defer { try? fm.removeItem(at: replacementDir) }

        let sameVolumeStagedURL = replacementDir.appendingPathComponent("staged-\(UUID().uuidString).app", isDirectory: true)
        let backupURL = replacementDir.appendingPathComponent("backup-\(UUID().uuidString).app", isDirectory: true)

        try await lcRunOffMain {
            let localFM = FileManager.default
            do {
                try localFM.moveItem(at: stagedBundleURL, to: sameVolumeStagedURL)
            } catch {
                // Cross-volume/container move fallback: copy into same-container replacement directory.
                try localFM.copyItem(at: stagedBundleURL, to: sameVolumeStagedURL)
                try? localFM.removeItem(at: stagedBundleURL)
            }
        }

        var didMoveExistingToBackup = false
        var didInstallIntoDestination = false

        let finalNewApp: LCAppInfo
        do {
            if fm.fileExists(atPath: destinationURL.path) {
                if isReplace {
                    try fm.moveItem(at: destinationURL, to: backupURL)
                    didMoveExistingToBackup = true
                } else {
                    try fm.removeItem(at: destinationURL)
                }
            }
            try fm.moveItem(at: sameVolumeStagedURL, to: destinationURL)
            didInstallIntoDestination = true

            guard let initializedApp = LCAppInfo(bundlePath: destinationURL.path) else {
                throw "lc.appList.appInfoInitError".loc
            }
            initializedApp.relativeBundlePath = appRelativePath
            initializedApp.isShared = isSharedTarget
            initializedApp.clearIconCache()

            if !initializedApp.is32bit,
               let resolvedBundleId = initializedApp.bundleIdentifier(), !resolvedBundleId.isEmpty {
                if let importedDataURL {
                    if let importWarning = try await restoreImportedContainerData(
                        from: importedDataURL,
                        for: initializedApp,
                        bundleId: resolvedBundleId,
                        isReplace: isReplace,
                        isSharedTarget: isSharedTarget,
                        sharedModel: sharedModel
                    ) {
                        warningMessage = warningMessage.map { "\($0)\n\n\(importWarning)" } ?? importWarning
                    }
                } else if !isReplace {
                    let folderName = UUID().uuidString
                    let initialContainer = LCContainer.makeNewContainer(
                        folderName: folderName,
                        name: folderName,
                        isShared: isSharedTarget
                    )
                    initialContainer.makeLCContainerInfoPlist(
                        appIdentifier: resolvedBundleId,
                        keychainGroupId: LCContainer.allocateKeychainGroupId()
                    )
                    initializedApp.containers = [initialContainer]
                    initializedApp.dataUUID = folderName
                    initializedApp.save()
                    if !isSharedTarget && !sharedModel.appDataFolderNames.contains(folderName) {
                        sharedModel.appDataFolderNames.append(folderName)
                    }
                }
            }

            finalNewApp = initializedApp
        } catch {
            // Roll back destination from temporary backup if post-install initialization or restore failed.
            if didInstallIntoDestination, fm.fileExists(atPath: destinationURL.path) {
                try? fm.removeItem(at: destinationURL)
            }
            if didMoveExistingToBackup, fm.fileExists(atPath: backupURL.path) {
                try? fm.moveItem(at: backupURL, to: destinationURL)
            }
            throw error
        }

        let delegateToAssign = appToReplace?.delegate ?? sharedModel.appModelDelegate
        let newAppModel = LCAppModel(appInfo: finalNewApp, delegate: delegateToAssign)

        if let appToReplace {
            if appToReplace.uiIsHidden {
                sharedModel.hiddenApps.removeAll { $0 == appToReplace }
                sharedModel.hiddenApps.append(newAppModel)
            } else {
                sharedModel.apps.removeAll { $0 == appToReplace }
                sharedModel.apps.append(newAppModel)
            }
            sharedModel.arm32EmuApps.removeAll { $0 == appToReplace }
            if finalNewApp.is32bitEmulator {
                sharedModel.arm32EmuApps.append(newAppModel)
            }
        } else {
            sharedModel.apps.append(newAppModel)
            if finalNewApp.is32bitEmulator {
                sharedModel.arm32EmuApps.append(newAppModel)
            }
        }

        if sharedModel.multiLCStatus != 2 {
            var schemes = Set<String>()
            for app in sharedModel.apps {
                if let appSchemes = app.appInfo.urlSchemes() as? [String] {
                    schemes.formUnion(appSchemes)
                }
            }
            UserDefaults.lcShared().set(Array(schemes), forKey: "LCGuestURLSchemes")
        }

        AltStoreSourcesViewModel.shared.recomputeAvailableUpdates()
        LCAppStorageSizeStore.shared.invalidateApp(relativeBundlePath: appRelativePath, includeBundle: true)
        progressHandler?(1.0, "Installed")

        return LCAppInstallOutcome(installedApp: newAppModel, warningMessage: warningMessage)
    }

    /// Restores bundled `LCContainerData` into a live container folder for `finalNewApp`.
    /// When replacing an existing app, creates a separate container rather than overwriting existing data.
    private static func restoreImportedContainerData(
        from importedDataURL: URL,
        for finalNewApp: LCAppInfo,
        bundleId: String,
        isReplace: Bool,
        isSharedTarget: Bool,
        sharedModel: SharedModel
    ) async throws -> String? {
        let existingContainers = finalNewApp.containers
        if isReplace && existingContainers.count >= SharedModel.keychainAccessGroupCount {
            return "App updated, but bundled container data was skipped because this app already uses the maximum number of containers."
        }

        let chosenGroup = LCContainer.allocateKeychainGroupId(excluding: existingContainers)

        let dataBaseURL = isSharedTarget ? LCPath.lcGroupDataPath : LCPath.dataPath
        let folderName = UUID().uuidString
        let containerDestURL = dataBaseURL.appendingPathComponent(folderName, isDirectory: true)

        try await lcRunOffMain {
            let fm = FileManager.default
            // Strip any symbolic links inside imported container data before relocating next to sibling
            // app containers so external IPAs can never point out of their own sandbox directory.
            if let enumerator = fm.enumerator(
                at: importedDataURL,
                includingPropertiesForKeys: [.isSymbolicLinkKey],
                options: []
            ) {
                var symlinkURLs: [URL] = []
                for case let itemURL as URL in enumerator {
                    if (try? itemURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                        symlinkURLs.append(itemURL)
                        enumerator.skipDescendants()
                    }
                }
                for symURL in symlinkURLs {
                    try? fm.removeItem(at: symURL)
                }
            }

            try fm.createDirectory(at: dataBaseURL, withIntermediateDirectories: true)
            if fm.fileExists(atPath: containerDestURL.path) {
                try fm.removeItem(at: containerDestURL)
            }
            try fm.moveItem(at: importedDataURL, to: containerDestURL)
            let tmpDir = containerDestURL.appendingPathComponent("tmp", isDirectory: true)
            let tmpValues = try? tmpDir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if tmpValues?.isSymbolicLink == true || tmpValues?.isDirectory == false {
                try? fm.removeItem(at: tmpDir)
            }
            if !fm.fileExists(atPath: tmpDir.path) {
                try? fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            }
            let plistURL = containerDestURL.appendingPathComponent("LCContainerInfo.plist")
            let plistValues = try? plistURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if plistValues?.isSymbolicLink == true || (plistValues != nil && plistValues?.isRegularFile != true) {
                try? fm.removeItem(at: plistURL)
            }
        }

        let importedInfoPlistURL = containerDestURL.appendingPathComponent("LCContainerInfo.plist")
        let restoredContainer: LCContainer
        if FileManager.default.fileExists(atPath: importedInfoPlistURL.path) {
            let container = LCContainer(infoDict: ["folderName": folderName, "name": "Imported Data"], isShared: isSharedTarget)
            container.loadName()
            if container.name == "ERROR" || container.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                container.name = "Imported Data"
            }
            restoredContainer = container
        } else {
            restoredContainer = LCContainer.makeNewContainer(
                folderName: folderName,
                name: isReplace ? "Imported Data" : folderName,
                isShared: isSharedTarget
            )
        }

        restoredContainer.makeLCContainerInfoPlist(appIdentifier: bundleId, keychainGroupId: chosenGroup)

        if isReplace {
            var updated = existingContainers
            updated.append(restoredContainer)
            finalNewApp.containers = updated
        } else {
            finalNewApp.containers = [restoredContainer]
        }
        finalNewApp.dataUUID = folderName
        finalNewApp.save()

        if !isSharedTarget && !sharedModel.appDataFolderNames.contains(folderName) {
            sharedModel.appDataFolderNames.append(folderName)
        }
        return nil
    }
}
