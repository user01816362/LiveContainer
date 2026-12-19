//
//  LCDownloadView.swift
//  LiveContainerSwiftUI
//
//  Persistent background download queue, shared IPA/Module installers,
//  and non-blocking Liquid Glass download UI.
//

import Combine
import Observation
import os
import SwiftUI
import UIKit
import UserNotifications

public enum LCDownloadKind: Codable, Hashable, Sendable {
    case ipa(
        sourceURL: String?,
        version: String?,
        buildVersion: String?,
        targetAppBundleId: String?,
        ignoreUpdateKeyAfterInstall: String? = nil
    )
    case module(destinationFolderPath: String)

    private enum CodingKeys: String, CodingKey {
        case ipa
        case module
        case tweak
    }

    private enum IPACodingKeys: String, CodingKey {
        case sourceURL
        case version
        case buildVersion
        case targetAppBundleId
        case ignoreUpdateKeyAfterInstall
    }

    private enum ModuleCodingKeys: String, CodingKey {
        case destinationFolderPath
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.ipa) {
            let nested = try container.nestedContainer(keyedBy: IPACodingKeys.self, forKey: .ipa)
            self = .ipa(
                sourceURL: try nested.decodeIfPresent(String.self, forKey: .sourceURL),
                version: try nested.decodeIfPresent(String.self, forKey: .version),
                buildVersion: try nested.decodeIfPresent(String.self, forKey: .buildVersion),
                targetAppBundleId: try nested.decodeIfPresent(String.self, forKey: .targetAppBundleId),
                ignoreUpdateKeyAfterInstall: try nested.decodeIfPresent(String.self, forKey: .ignoreUpdateKeyAfterInstall)
            )
        } else if container.contains(.module) {
            let nested = try container.nestedContainer(keyedBy: ModuleCodingKeys.self, forKey: .module)
            self = .module(
                destinationFolderPath: try nested.decode(String.self, forKey: .destinationFolderPath)
            )
        } else if container.contains(.tweak) {
            let nested = try container.nestedContainer(keyedBy: ModuleCodingKeys.self, forKey: .tweak)
            self = .module(
                destinationFolderPath: try nested.decode(String.self, forKey: .destinationFolderPath)
            )
        } else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Unknown LCDownloadKind case")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .ipa(sourceURL, version, buildVersion, targetAppBundleId, ignoreUpdateKeyAfterInstall):
            var nested = container.nestedContainer(keyedBy: IPACodingKeys.self, forKey: .ipa)
            try nested.encodeIfPresent(sourceURL, forKey: .sourceURL)
            try nested.encodeIfPresent(version, forKey: .version)
            try nested.encodeIfPresent(buildVersion, forKey: .buildVersion)
            try nested.encodeIfPresent(targetAppBundleId, forKey: .targetAppBundleId)
            try nested.encodeIfPresent(ignoreUpdateKeyAfterInstall, forKey: .ignoreUpdateKeyAfterInstall)
        case let .module(destinationFolderPath):
            var nested = container.nestedContainer(keyedBy: ModuleCodingKeys.self, forKey: .module)
            try nested.encode(destinationFolderPath, forKey: .destinationFolderPath)
        }
    }
}

public struct LCDownloadTaskItem: Identifiable, Codable, Hashable, Sendable {
    public enum State: Codable, Hashable, Sendable {
        case queued
        case downloading
        case paused
        case installing(String)
        case completed
        case failed(String)

        var isActive: Bool {
            switch self {
            case .queued, .downloading, .installing:
                return true
            case .paused, .completed, .failed:
                return false
            }
        }

        var isFinished: Bool {
            switch self {
            case .completed, .failed:
                return true
            case .queued, .downloading, .paused, .installing:
                return false
            }
        }

        var isInstalling: Bool {
            if case .installing = self { return true }
            return false
        }

        var failedMessage: String? {
            if case .failed(let message) = self { return message }
            return nil
        }
    }

    public let id: UUID
    public let url: URL
    public var displayName: String
    public var iconURL: URL?
    public var kind: LCDownloadKind
    public var state: State
    public var progress: Double
    public var receivedBytes: Int64
    public var totalBytes: Int64
    public var taskIdentifier: Int?
    public let createdAt: Date

    var targetBundleId: String? {
        if case let .ipa(_, _, _, targetId, _) = kind {
            return targetId
        }
        return nil
    }

    var targetVersion: String? {
        if case let .ipa(_, version, _, _, _) = kind {
            return version
        }
        return nil
    }

    var statusText: String {
        switch state {
        case .queued:
            return "Queued"
        case .downloading:
            if totalBytes > 0 {
                return "\(ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))"
            } else if receivedBytes > 0 {
                return ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)
            }
            return "lc.download.downloading".loc
        case .paused:
            if totalBytes > 0 {
                return "Paused · \(ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))"
            }
            return "Paused"
        case .installing(let phase):
            return phase
        case .completed:
            return "Installed"
        case .failed(let message):
            return message
        }
    }
}

public struct LCAppInstallOutcome: Sendable {
    let installedApp: LCAppModel?
    let warningMessage: String?
}

/// High-frequency download/install progress isolated from `LCDownloadManager`'s `@Published` queue
/// so byte ticks never invalidate root SwiftUI view trees.
@MainActor
@Observable
public final class LCDownloadProgressStore {
    @MainActor
    @Observable
    final class Entry {
        var progress: Double = 0
        var detail: String = ""
        var speedText: String = ""
    }

    @ObservationIgnored
    private var entries: [UUID: Entry] = [:]

    public nonisolated init() {}

    private func entry(for id: UUID) -> Entry {
        if let existing = entries[id] {
            return existing
        }
        let created = Entry()
        entries[id] = created
        return created
    }

    public func progress(for id: UUID) -> Double {
        entry(for: id).progress
    }

    public func detail(for id: UUID) -> String {
        entry(for: id).detail
    }

    public func speedText(for id: UUID) -> String {
        entry(for: id).speedText
    }

    func update(id: UUID, progress: Double, detail: String, speedText: String) {
        let clamped = min(max(progress, 0), 1)
        let target = entry(for: id)
        target.progress = clamped
        target.detail = detail
        target.speedText = speedText
    }

    func updateStage(id: UUID, progress: Double, detail: String) {
        let clamped = min(max(progress, 0), 1)
        let target = entry(for: id)
        target.progress = clamped
        target.detail = detail
        target.speedText = ""
    }

    func clear(id: UUID) {
        if let removed = entries.removeValue(forKey: id) {
            removed.progress = 0
            removed.detail = ""
            removed.speedText = ""
        }
    }

    func prune(keeping validIds: Set<UUID>) {
        for key in Array(entries.keys) where !validIds.contains(key) {
            entries.removeValue(forKey: key)
        }
    }
}

/// Thread-safe RAII wrapper ensuring `beginBackgroundTask` always supplies an `expirationHandler`
/// and `endBackgroundTask` is called at most once.
private final class LCBackgroundTaskGuard: @unchecked Sendable {
    private struct State {
        var taskId: UIBackgroundTaskIdentifier = .invalid
        var didEnd = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    @MainActor
    init(name: String, onExpire: (@Sendable () -> Void)? = nil) {
        let id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            onExpire?()
            self?.end()
        }
        let shouldEndImmediately = state.withLock { s -> Bool in
            if s.didEnd {
                return true
            }
            s.taskId = id
            return false
        }
        if shouldEndImmediately && id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    func end() {
        let idToEnd = state.withLock { s -> UIBackgroundTaskIdentifier in
            guard !s.didEnd else { return .invalid }
            s.didEnd = true
            let id = s.taskId
            s.taskId = .invalid
            return id
        }
        guard idToEnd != .invalid else { return }
        Task { @MainActor in
            UIApplication.shared.endBackgroundTask(idToEnd)
        }
    }
}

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

final class LCPendingDownloadPreInstallRequest: Identifiable, @unchecked Sendable {
    let id = UUID()
    let downloadItemId: UUID
    let session: LCPackageStagingSession
    let originalBundleId: String?
    let sourceURL: String?
    let sourceVersion: String?
    let sourceBuildVersion: String?
    let targetRelPath: String?
    let ignoreUpdateKeyAfterInstall: String?
    let chooseAppToReplace: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)?

    init(
        downloadItemId: UUID,
        session: LCPackageStagingSession,
        originalBundleId: String?,
        sourceURL: String?,
        sourceVersion: String?,
        sourceBuildVersion: String?,
        targetRelPath: String?,
        ignoreUpdateKeyAfterInstall: String?,
        chooseAppToReplace: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)? = nil
    ) {
        self.downloadItemId = downloadItemId
        self.session = session
        self.originalBundleId = originalBundleId
        self.sourceURL = sourceURL
        self.sourceVersion = sourceVersion
        self.sourceBuildVersion = sourceBuildVersion
        self.targetRelPath = targetRelPath
        self.ignoreUpdateKeyAfterInstall = ignoreUpdateKeyAfterInstall
        self.chooseAppToReplace = chooseAppToReplace
    }
}

public final class LCDownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate, @unchecked Sendable {
    public static let shared = LCDownloadManager()
    private static let sessionIdentifier = "com.kdt.livecontainer.downloads"

    @MainActor @Published public private(set) var items: [LCDownloadTaskItem] = []
    @MainActor @Published public var isQueueSheetPresented = false
    @MainActor @Published public var isPillDismissed = false
    @MainActor @Published public var alertTitle: String = "lc.common.error".loc
    @MainActor @Published public var alertMessage: String? = nil
    @MainActor @Published var pendingPreInstallRequest: LCPendingDownloadPreInstallRequest? = nil

    public let progressStore = LCDownloadProgressStore()
    private let progressSubject = PassthroughSubject<(UUID, Double), Never>()

    @MainActor private var pendingPreInstallQueue: [LCPendingDownloadPreInstallRequest] = []
    @MainActor private var pillAutoDismissTask: Task<Void, Never>?
    @MainActor private var bgCompletionHandler: (() -> Void)?
    @MainActor private var hasHydratedItems = false
    @MainActor private var didCheckNotificationAuth = false
    @MainActor private var latestByteCounts: [UUID: (received: Int64, total: Int64)] = [:]

    private struct ThroughputSample {
        var timestamp: CFAbsoluteTime
        var totalBytes: Int64
        var ewmaBytesPerSecond: Double
    }

    private let lock = NSLock()
    private let persistSerialQueue = DispatchQueue(label: "com.kdt.livecontainer.downloads.persist", qos: .utility)
    private var backgroundSession: URLSession!
    private var preloadedItemsSnapshot: [LCDownloadTaskItem] = []
    private var taskIdToItemId: [Int: UUID] = [:]
    private var resumeDataByItemId: [UUID: Data] = [:]
    private var lastProgressPublish: [UUID: CFAbsoluteTime] = [:]
    private var throughputByItemId: [UUID: ThroughputSample] = [:]
    private var pendingBackgroundDeliveries = 0
    private var didReceiveBackgroundEventsFinish = false
    private var inFlightDeliveryItemIds: Set<UUID> = []

    private static var storeDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("LCDownloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private static var metadataFileURL: URL {
        storeDirectory.appendingPathComponent("tasks.json")
    }

    private static func resumeFileURL(for itemId: UUID) -> URL {
        storeDirectory.appendingPathComponent("\(itemId.uuidString).resume")
    }

    /// Removes orphaned `.download` and `.resume` files in `Caches/LCDownloads` whose task IDs no longer appear in persisted tasks.
    nonisolated static func cleanupOrphanedDownloads(fileManager fm: FileManager = .default) {
        let dir = storeDirectory
        let persistedIDs: Set<String> = {
            guard let data = try? Data(contentsOf: metadataFileURL),
                  let decoded = try? JSONDecoder().decode([LCDownloadTaskItem].self, from: data) else {
                return []
            }
            return Set(decoded.filter { $0.state.isActive || $0.state == .paused }.map { $0.id.uuidString })
        }()

        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for fileURL in entries where fileURL.pathExtension == "download" || fileURL.pathExtension == "resume" {
            let stem = fileURL.deletingPathExtension().lastPathComponent
            if !persistedIDs.contains(stem) {
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    private override init() {
        super.init()

        var preloadedItems: [LCDownloadTaskItem] = []
        if let data = try? Data(contentsOf: Self.metadataFileURL),
           let decoded = try? JSONDecoder().decode([LCDownloadTaskItem].self, from: data) {
            preloadedItems = decoded
            lock.withLock {
                self.preloadedItemsSnapshot = decoded
                for item in decoded {
                    if let tid = item.taskIdentifier {
                        taskIdToItemId[tid] = item.id
                    }
                }
            }
        }

        // Hydrate `items` synchronously before creating URLSession so cold background-wake
        // deliveries (`didFinishDownloadingTo:`) always find their persisted task records.
        if Thread.isMainThread {
            let initialItems = preloadedItems
            MainActor.assumeIsolated {
                self.items = initialItems
                self.hasHydratedItems = true
                self.seedProgressStore(from: initialItems)
                self.dismissPillIfOnlyCompleted(in: initialItems)
            }
        }

        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        if let appGroupID = LCSharedUtils.appGroupID(), !appGroupID.isEmpty, appGroupID != "Unknown" {
            config.sharedContainerIdentifier = appGroupID
        }
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.waitsForConnectivity = true
        config.httpMaximumConnectionsPerHost = 4

        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.name = "com.kdt.livecontainer.downloads.delegate"
        self.backgroundSession = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)

        Task { @MainActor in
            self.ensureItemsHydrated()
            self.reconnectBackgroundSessionTasks()
        }
    }

    public func progressPublisher(for itemId: UUID) -> AnyPublisher<Double, Never> {
        progressSubject
            .filter { $0.0 == itemId }
            .map(\.1)
            .eraseToAnyPublisher()
    }

    @MainActor
    private func ensureItemsHydrated() {
        guard !hasHydratedItems else { return }
        let snapshot = lock.withLock { preloadedItemsSnapshot }
        items = snapshot
        hasHydratedItems = true
        seedProgressStore(from: snapshot)
        dismissPillIfOnlyCompleted(in: snapshot)
    }

    @MainActor
    private var hasActiveOrPausedItems: Bool {
        items.contains { $0.state.isActive || $0.state == .paused }
            || pendingPreInstallRequest != nil
            || !pendingPreInstallQueue.isEmpty
    }

    @MainActor
    private func dismissPillIfOnlyCompleted(in list: [LCDownloadTaskItem]) {
        guard !list.isEmpty else { return }
        let hasActivePausedOrFailed = list.contains {
            $0.state.isActive || $0.state == .paused || $0.state.failedMessage != nil
        }
        if !hasActivePausedOrFailed {
            isPillDismissed = true
        }
    }

    @MainActor
    private func cancelPillAutoDismiss() {
        pillAutoDismissTask?.cancel()
        pillAutoDismissTask = nil
    }

    @MainActor
    private func scheduleCompletedPillAutoDismissIfIdle() {
        cancelPillAutoDismiss()
        guard !hasActiveOrPausedItems else { return }
        pillAutoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(4.5))
            guard !Task.isCancelled, let self else { return }
            guard !self.hasActiveOrPausedItems else { return }
            withAnimation(.easeInOut(duration: 0.25)) {
                self.isPillDismissed = true
            }
            self.pillAutoDismissTask = nil
        }
    }

    @MainActor
    public func dismissPill(clearingCompletedOnly: Bool = true) {
        cancelPillAutoDismiss()
        withAnimation(.easeInOut(duration: 0.25)) {
            isPillDismissed = true
        }
        guard clearingCompletedOnly else { return }
        let completedIds = items.filter { $0.state == .completed }.map(\.id)
        guard !completedIds.isEmpty else { return }
        for id in completedIds {
            removePersistedResumeData(for: id)
            latestByteCounts.removeValue(forKey: id)
            progressStore.clear(id: id)
        }
        items.removeAll { $0.state == .completed }
        persistQueue()
    }

    @MainActor
    private func seedProgressStore(from list: [LCDownloadTaskItem]) {
        for item in list {
            latestByteCounts[item.id] = (item.receivedBytes, item.totalBytes)
            let detail = Self.formatByteProgress(received: item.receivedBytes, total: item.totalBytes)
            progressStore.update(id: item.id, progress: item.progress, detail: detail, speedText: "")
        }
    }

    @MainActor
    public func handleEventsForBackgroundSession(identifier: String, completionHandler: @escaping () -> Void) {
        ensureItemsHydrated()
        guard identifier == Self.sessionIdentifier else {
            completionHandler()
            return
        }
        bgCompletionHandler = completionHandler
        completeBackgroundSessionIfReady()
    }

    @MainActor
    private func completeBackgroundSessionIfReady() {
        let shouldFinish = lock.withLock { () -> Bool in
            guard didReceiveBackgroundEventsFinish && pendingBackgroundDeliveries == 0 else {
                return false
            }
            didReceiveBackgroundEventsFinish = false
            return true
        }
        guard shouldFinish, let handler = bgCompletionHandler else { return }
        bgCompletionHandler = nil
        handler()
    }

    @MainActor
    private func finishBackgroundDelivery(itemId: UUID?) {
        lock.withLock {
            pendingBackgroundDeliveries = max(0, pendingBackgroundDeliveries - 1)
            if let itemId {
                inFlightDeliveryItemIds.remove(itemId)
            }
        }
        completeBackgroundSessionIfReady()
    }

    @MainActor
    public var activeCount: Int {
        items.filter { $0.state.isActive }.count
    }

    @MainActor
    public var hasUnfinishedOrRecentItems: Bool {
        !items.isEmpty
    }

    @MainActor
    public func activeTask(forTargetId targetId: String) -> LCDownloadTaskItem? {
        items.first { item in
            guard item.state.isActive else { return false }
            return item.targetBundleId == targetId
        }
    }

    @MainActor
    public func activeTask(forBundleId bundleId: String) -> LCDownloadTaskItem? {
        activeTask(forTargetId: bundleId)
    }

    @MainActor
    public func activeTask(forURL url: URL) -> LCDownloadTaskItem? {
        items.first { $0.url == url && ($0.state.isActive || $0.state == .paused) }
    }

    @MainActor
    private func showAlert(title: String, message: String) {
        alertTitle = title
        alertMessage = message
    }

    @MainActor
    private func requestNotificationPermissionLazilyIfNeeded() {
        guard !didCheckNotificationAuth else { return }
        didCheckNotificationAuth = true
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            if settings.authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
        }
    }

    @MainActor
    private func postBackgroundNotificationIfNeeded(title: String, body: String, itemId: UUID) {
        guard UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "lc.download.\(itemId.uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    @MainActor
    @discardableResult
    public func enqueueAppDownload(
        url: URL,
        displayName: String,
        iconURL: URL? = nil,
        sourceURL: String? = nil,
        version: String? = nil,
        buildVersion: String? = nil,
        targetAppBundleId: String? = nil,
        targetRelativePath: String? = nil,
        ignoreUpdateKeyAfterInstall: String? = nil,
        expectedBytes: Int64? = nil
    ) -> LCDownloadTaskItem {
        ensureItemsHydrated()
        requestNotificationPermissionLazilyIfNeeded()

        let targetId = targetRelativePath ?? targetAppBundleId
        let matchingKeys = Set([targetRelativePath, targetAppBundleId].compactMap { value -> String? in
            guard let value, !value.isEmpty else { return nil }
            return value
        })

        // Deduplicate by (url, targetId) so updating two clones with the same IPA URL does not collide.
        if let idx = items.firstIndex(where: { $0.url == url && $0.targetBundleId == targetId && $0.state.isActive }) {
            if let ignoreUpdateKeyAfterInstall,
               case let .ipa(sURL, ver, build, tId, existingIgnore) = items[idx].kind,
               existingIgnore != ignoreUpdateKeyAfterInstall {
                items[idx].kind = .ipa(
                    sourceURL: sURL,
                    version: ver,
                    buildVersion: build,
                    targetAppBundleId: tId,
                    ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall
                )
                persistQueue()
            }
            cancelPillAutoDismiss()
            isPillDismissed = false
            return items[idx]
        }

        // Prevent two different versions (including paused tasks) of the same target app from racing.
        if !matchingKeys.isEmpty {
            let conflicting = items.filter { item in
                guard let existingTarget = item.targetBundleId, matchingKeys.contains(existingTarget) else {
                    return false
                }
                return (item.url != url || existingTarget != targetId) && (item.state.isActive || item.state == .paused)
            }
            for item in conflicting {
                if case .installing = item.state {
                    // Installation is already writing to disk; keep the in-flight install alive.
                    cancelPillAutoDismiss()
                    isPillDismissed = false
                    return item
                }
                cancel(item)
            }
        }

        let item = LCDownloadTaskItem(
            id: UUID(),
            url: url,
            displayName: displayName.isEmpty ? url.lastPathComponent : displayName,
            iconURL: iconURL,
            kind: .ipa(
                sourceURL: sourceURL,
                version: version,
                buildVersion: buildVersion,
                targetAppBundleId: targetId,
                ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall
            ),
            state: .downloading,
            progress: 0,
            receivedBytes: 0,
            totalBytes: expectedBytes ?? 0,
            taskIdentifier: nil,
            createdAt: Date()
        )
        return startTask(for: item, expectedBytes: expectedBytes)
    }

    @MainActor
    @discardableResult
    public func enqueueModuleDownload(url: URL, displayName: String? = nil, destinationFolder: URL) -> LCDownloadTaskItem {
        ensureItemsHydrated()
        requestNotificationPermissionLazilyIfNeeded()

        let targetKind = LCDownloadKind.module(destinationFolderPath: destinationFolder.path)
        if let existing = items.first(where: { $0.url == url && $0.kind == targetKind && $0.state.isActive }) {
            cancelPillAutoDismiss()
            isPillDismissed = false
            return existing
        }
        let item = LCDownloadTaskItem(
            id: UUID(),
            url: url,
            displayName: (displayName?.isEmpty == false ? displayName! : url.lastPathComponent),
            iconURL: nil,
            kind: .module(destinationFolderPath: destinationFolder.path),
            state: .downloading,
            progress: 0,
            receivedBytes: 0,
            totalBytes: 0,
            taskIdentifier: nil,
            createdAt: Date()
        )
        return startTask(for: item, expectedBytes: nil)
    }

    /// Routes local `.ipa` / `.tipa` imports through the unified download/install queue so they
    /// appear in `LCDownloadPillBar` and `LCDownloadQueueSheet` with stage progress.
    @MainActor
    @discardableResult
    func enqueueLocalIPAInstall(
        url: URL,
        displayName: String? = nil,
        deleteSourceOnFinish: Bool = false,
        forceEdit: Bool = false,
        chooseAppToReplace: (@MainActor ([AppReplaceOption]) async -> AppReplaceOption?)? = nil
    ) -> LCDownloadTaskItem {
        ensureItemsHydrated()

        let resolvedTitle: String = {
            if let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return displayName
            }
            let stem = url.deletingPathExtension().lastPathComponent
            return stem.isEmpty ? url.lastPathComponent : stem
        }()

        let item = LCDownloadTaskItem(
            id: UUID(),
            url: url,
            displayName: resolvedTitle,
            iconURL: nil,
            kind: .ipa(
                sourceURL: nil,
                version: nil,
                buildVersion: nil,
                targetAppBundleId: nil,
                ignoreUpdateKeyAfterInstall: nil
            ),
            state: .installing("Preparing…"),
            progress: 0,
            receivedBytes: 0,
            totalBytes: 0,
            taskIdentifier: nil,
            createdAt: Date()
        )
        items.insert(item, at: 0)
        progressStore.updateStage(id: item.id, progress: 0.02, detail: "Preparing…")
        cancelPillAutoDismiss()
        isPillDismissed = false
        persistQueue()

        let itemId = item.id
        let shouldEdit = forceEdit || LCUtils.appGroupUserDefault.bool(forKey: "LCEditBeforeInstall")

        Task { @MainActor [weak self] in
            guard let self else { return }
            self.lock.withLock { _ = self.inFlightDeliveryItemIds.insert(itemId) }
            defer {
                self.lock.withLock { _ = self.inFlightDeliveryItemIds.remove(itemId) }
            }

            do {
                if shouldEdit {
                    let stagedSession = try await LCAppInstaller.stageIPA(
                        at: url,
                        sourceIPAURLToDeleteOnFinish: deleteSourceOnFinish ? url : nil,
                        progressHandler: { [weak self] fraction, label in
                            guard let self else { return }
                            self.updateInstallProgress(itemId: itemId, fraction: fraction, phase: label)
                        }
                    )
                    if deleteSourceOnFinish {
                        try? FileManager.default.removeItem(at: url)
                    }
                    let originalBundleId = LCAppInfo(bundlePath: stagedSession.stagedAppURL.path)?.bundleIdentifier()
                    let request = LCPendingDownloadPreInstallRequest(
                        downloadItemId: itemId,
                        session: stagedSession,
                        originalBundleId: originalBundleId,
                        sourceURL: nil,
                        sourceVersion: nil,
                        sourceBuildVersion: nil,
                        targetRelPath: nil,
                        ignoreUpdateKeyAfterInstall: nil,
                        chooseAppToReplace: chooseAppToReplace
                    )
                    await self.enqueuePreInstallRequest(request)
                    return
                }

                defer {
                    if deleteSourceOnFinish {
                        try? FileManager.default.removeItem(at: url)
                    }
                }

                let outcome = try await LCAppInstaller.installIPA(
                    at: url,
                    chooseAppToReplace: chooseAppToReplace,
                    progressHandler: { [weak self] fraction, label in
                        guard let self else { return }
                        self.updateInstallProgress(itemId: itemId, fraction: fraction, phase: label)
                    }
                )

                if outcome.installedApp == nil && outcome.warningMessage == nil {
                    // User cancelled installation or authentication.
                    self.items.removeAll { $0.id == itemId }
                    self.progressStore.clear(id: itemId)
                    self.persistQueue()
                    return
                }

                if let liveIdx = self.items.firstIndex(where: { $0.id == itemId }) {
                    self.items[liveIdx].progress = 1.0
                    self.items[liveIdx].state = .completed
                    self.progressStore.updateStage(id: itemId, progress: 1.0, detail: "Installed")
                    self.progressSubject.send((itemId, 1.0))
                    self.persistQueue()
                    self.postBackgroundNotificationIfNeeded(
                        title: "Installed \(self.items[liveIdx].displayName)",
                        body: "Finished installing in LiveContainer.",
                        itemId: itemId
                    )
                    self.scheduleCompletedPillAutoDismissIfIdle()
                }

                if let warning = outcome.warningMessage {
                    self.showAlert(
                        title: outcome.installedApp != nil ? "Warning" : "lc.common.error".loc,
                        message: warning
                    )
                }
            } catch {
                if deleteSourceOnFinish {
                    try? FileManager.default.removeItem(at: url)
                }
                if let liveIdx = self.items.firstIndex(where: { $0.id == itemId }) {
                    self.items[liveIdx].state = .failed(error.localizedDescription)
                    self.progressStore.updateStage(id: itemId, progress: 0, detail: error.localizedDescription)
                    self.persistQueue()
                    self.postBackgroundNotificationIfNeeded(
                        title: "Download Failed: \(self.items[liveIdx].displayName)",
                        body: error.localizedDescription,
                        itemId: itemId
                    )
                }
                self.showAlert(title: "lc.common.error".loc, message: error.localizedDescription)
            }
        }

        return item
    }

    @MainActor
    private func startTask(for item: LCDownloadTaskItem, expectedBytes: Int64?) -> LCDownloadTaskItem {
        var newItem = item

        // Disk-space pre-flight check before starting a download.
        let estimatedBytes: Int64? = {
            if let expectedBytes, expectedBytes > 0 { return expectedBytes }
            if item.totalBytes > 0 { return item.totalBytes }
            return nil
        }()
        do {
            try LCAppInstaller.checkAvailableDiskSpace(expectedBytes: estimatedBytes, at: LCPath.bundlePath)
        } catch {
            newItem.state = .failed(error.localizedDescription)
            newItem.taskIdentifier = nil
            if let index = items.firstIndex(where: { $0.id == newItem.id }) {
                items[index] = newItem
            } else {
                items.insert(newItem, at: 0)
            }
            progressStore.updateStage(id: newItem.id, progress: 0, detail: error.localizedDescription)
            cancelPillAutoDismiss()
            isPillDismissed = false
            persistQueue()
            showAlert(title: "lc.common.error".loc, message: error.localizedDescription)
            return newItem
        }

        let resumeData = consumeResumeData(for: item.id)
        let task: URLSessionDownloadTask
        if let resumeData {
            task = backgroundSession.downloadTask(withResumeData: resumeData)
        } else {
            task = backgroundSession.downloadTask(with: item.url)
        }
        newItem.taskIdentifier = task.taskIdentifier
        newItem.state = .downloading

        lock.withLock {
            taskIdToItemId[task.taskIdentifier] = newItem.id
            throughputByItemId.removeValue(forKey: newItem.id)
            lastProgressPublish.removeValue(forKey: newItem.id)
        }

        if let index = items.firstIndex(where: { $0.id == newItem.id }) {
            items[index] = newItem
        } else {
            items.insert(newItem, at: 0)
        }
        let initialDetail = Self.formatByteProgress(received: newItem.receivedBytes, total: newItem.totalBytes)
        progressStore.update(id: newItem.id, progress: newItem.progress, detail: initialDetail, speedText: "")
        progressSubject.send((newItem.id, newItem.progress))
        cancelPillAutoDismiss()
        isPillDismissed = false
        persistQueue()
        task.resume()
        return newItem
    }

    private func storeResumeData(_ data: Data, for itemId: UUID) {
        lock.withLock {
            resumeDataByItemId[itemId] = data
        }
        let fileURL = Self.resumeFileURL(for: itemId)
        persistSerialQueue.async {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private func consumeResumeData(for itemId: UUID) -> Data? {
        let inMemory = lock.withLock {
            resumeDataByItemId.removeValue(forKey: itemId)
        }
        let fileURL = Self.resumeFileURL(for: itemId)
        let resolved = inMemory ?? (try? Data(contentsOf: fileURL))
        persistSerialQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
        return resolved
    }

    private func removePersistedResumeData(for itemId: UUID) {
        lock.withLock {
            _ = resumeDataByItemId.removeValue(forKey: itemId)
        }
        let fileURL = Self.resumeFileURL(for: itemId)
        persistSerialQueue.async {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    @MainActor
    public func pause(_ item: LCDownloadTaskItem) {
        guard let taskId = item.taskIdentifier else { return }
        backgroundSession.getAllTasks { [weak self] tasks in
            guard let self, let dlTask = tasks.first(where: { $0.taskIdentifier == taskId }) as? URLSessionDownloadTask else {
                return
            }
            dlTask.cancel { resumeData in
                if let resumeData {
                    self.storeResumeData(resumeData, for: item.id)
                }
                Task { @MainActor in
                    self.lock.withLock {
                        _ = self.taskIdToItemId.removeValue(forKey: taskId)
                        self.throughputByItemId.removeValue(forKey: item.id)
                    }
                    if let index = self.items.firstIndex(where: { $0.id == item.id }) {
                        if let counts = self.latestByteCounts[item.id] {
                            self.items[index].receivedBytes = counts.received
                            self.items[index].totalBytes = counts.total
                            if counts.total > 0 {
                                self.items[index].progress = min(max(Double(counts.received) / Double(counts.total), 0), 1)
                            }
                        }
                        self.items[index].state = .paused
                        self.items[index].taskIdentifier = nil
                        let detail = Self.formatByteProgress(
                            received: self.items[index].receivedBytes,
                            total: self.items[index].totalBytes
                        )
                        self.progressStore.update(id: item.id, progress: self.items[index].progress, detail: detail, speedText: "")
                        self.persistQueue()
                    }
                }
            }
        }
    }

    @MainActor
    public func resume(_ item: LCDownloadTaskItem) {
        var copy = item
        copy.state = .downloading
        _ = startTask(for: copy, expectedBytes: copy.totalBytes > 0 ? copy.totalBytes : nil)
    }

    @MainActor
    public func retry(_ item: LCDownloadTaskItem) {
        removePersistedResumeData(for: item.id)
        var copy = item
        copy.progress = 0
        copy.receivedBytes = 0
        copy.state = .downloading
        latestByteCounts[item.id] = (0, copy.totalBytes)
        if copy.url.isFileURL {
            // Re-run local IPA install if the source file still exists.
            items.removeAll { $0.id == item.id }
            _ = enqueueLocalIPAInstall(url: copy.url, displayName: copy.displayName)
            return
        }
        _ = startTask(for: copy, expectedBytes: copy.totalBytes > 0 ? copy.totalBytes : nil)
    }

    @MainActor
    public func retryAllFailed() {
        let failedItems = items.filter {
            if case .failed = $0.state { return true }
            return false
        }
        for item in failedItems {
            retry(item)
        }
    }

    @MainActor
    public func cancel(_ item: LCDownloadTaskItem) {
        if let live = items.first(where: { $0.id == item.id }), case .installing = live.state {
            // Do not orphan an in-progress installation while files are being replaced/signed.
            return
        }
        if let taskId = item.taskIdentifier {
            backgroundSession.getAllTasks { tasks in
                tasks.first(where: { $0.taskIdentifier == taskId })?.cancel()
            }
            lock.withLock {
                _ = taskIdToItemId.removeValue(forKey: taskId)
            }
        }
        lock.withLock {
            throughputByItemId.removeValue(forKey: item.id)
            lastProgressPublish.removeValue(forKey: item.id)
        }
        removePersistedResumeData(for: item.id)
        latestByteCounts.removeValue(forKey: item.id)
        progressStore.clear(id: item.id)
        items.removeAll { $0.id == item.id }
        persistQueue()
    }

    @MainActor
    public func removeFinishedItem(_ item: LCDownloadTaskItem) {
        guard item.state.isFinished || item.state == .paused else { return }
        cancel(item)
    }

    @MainActor
    public func clearCompleted() {
        let finishedIds = items.filter { $0.state.isFinished }.map(\.id)
        for id in finishedIds {
            removePersistedResumeData(for: id)
            latestByteCounts.removeValue(forKey: id)
            progressStore.clear(id: id)
        }
        items.removeAll { $0.state.isFinished }
        persistQueue()
    }

    @MainActor
    private func reconnectBackgroundSessionTasks() {
        ensureItemsHydrated()
        backgroundSession.getAllTasks { [weak self] activeTasks in
            guard let self else { return }
            let taskStatesById = Dictionary(uniqueKeysWithValues: activeTasks.map { ($0.taskIdentifier, $0.state) })
            Task { @MainActor in
                let inFlightIds = self.lock.withLock { self.inFlightDeliveryItemIds }
                let queuedEditIds = Set(
                    ([self.pendingPreInstallRequest].compactMap { $0?.downloadItemId })
                    + self.pendingPreInstallQueue.map(\.downloadItemId)
                )
                var didMutate = false

                for index in self.items.indices {
                    let itemId = self.items[index].id
                    if inFlightIds.contains(itemId) || queuedEditIds.contains(itemId) {
                        continue
                    }
                    if let tid = self.items[index].taskIdentifier, let runningState = taskStatesById[tid] {
                        self.lock.withLock {
                            self.taskIdToItemId[tid] = itemId
                        }
                        if runningState == .running {
                            if self.items[index].state != .downloading {
                                self.items[index].state = .downloading
                                didMutate = true
                            }
                        } else if runningState == .suspended {
                            if self.items[index].state != .paused {
                                self.items[index].state = .paused
                                didMutate = true
                            }
                        }
                    } else if case .downloading = self.items[index].state {
                        self.items[index].state = .failed("Download interrupted before completion.")
                        self.items[index].taskIdentifier = nil
                        didMutate = true
                    } else if case .installing = self.items[index].state {
                        self.items[index].state = .failed("Installation interrupted before completion.")
                        self.items[index].taskIdentifier = nil
                        didMutate = true
                    }
                }
                if didMutate {
                    self.persistQueue()
                }
            }
        }
    }

    @MainActor
    private func persistQueue() {
        // Snapshot latest byte counts into persisted copies without mutating `@Published var items`.
        var snapshot = items.map { item -> LCDownloadTaskItem in
            var copy = item
            if let counts = latestByteCounts[item.id] {
                copy.receivedBytes = counts.received
                copy.totalBytes = counts.total
                if copy.state == .downloading || copy.state == .paused {
                    if counts.total > 0 {
                        copy.progress = min(max(Double(counts.received) / Double(counts.total), 0), 1)
                    }
                }
            }
            return copy
        }

        // Prioritize active/paused items over finished history when capping at 40 items.
        if snapshot.count > 40 {
            let liveItems = snapshot.filter { !$0.state.isFinished }
            let finishedItems = snapshot.filter { $0.state.isFinished }
            let remainingSlots = max(0, 40 - liveItems.count)
            snapshot = liveItems + Array(finishedItems.prefix(remainingSlots))
        }

        let validIds = Set(items.map(\.id))
        progressStore.prune(keeping: validIds)

        let destinationURL = Self.metadataFileURL
        let snapshotToPersist = snapshot
        persistSerialQueue.async {
            if let data = try? JSONEncoder().encode(snapshotToPersist) {
                try? data.write(to: destinationURL, options: .atomic)
            }
        }
    }

    @MainActor
    private func updateInstallProgress(itemId: UUID, fraction: Double, phase: String) {
        let clamped = min(max(fraction, 0), 1)
        progressStore.updateStage(id: itemId, progress: clamped, detail: phase)
        progressSubject.send((itemId, clamped))
        // Only mutate `@Published var items` when the phase label transitions (never on fraction ticks).
        if let liveIdx = items.firstIndex(where: { $0.id == itemId }) {
            if case .installing(let currentPhase) = items[liveIdx].state, currentPhase == phase {
                return
            }
            items[liveIdx].state = .installing(phase)
        }
    }

    nonisolated private static func formatByteProgress(received: Int64, total: Int64) -> String {
        if total > 0 {
            return "\(ByteCountFormatter.string(fromByteCount: received, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
        } else if received > 0 {
            return ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
        }
        return "lc.download.downloading".loc
    }

    nonisolated private static func formatSpeedAndETA(bytesPerSecond: Double, remainingBytes: Int64) -> String {
        guard bytesPerSecond >= 1024 else { return "" }
        let speedStr = "\(ByteCountFormatter.string(fromByteCount: Int64(bytesPerSecond), countStyle: .file))/s"
        if remainingBytes > 0 {
            let seconds = Int((Double(remainingBytes) / bytesPerSecond).rounded())
            if seconds >= 3600 {
                let h = seconds / 3600
                let m = (seconds % 3600) / 60
                return "\(speedStr) · \(h)h \(m)m"
            } else if seconds >= 60 {
                let m = seconds / 60
                let s = seconds % 60
                return "\(speedStr) · \(m)m \(s)s"
            } else if seconds > 0 {
                return "\(speedStr) · \(seconds)s"
            }
        }
        return speedStr
    }

    // MARK: - URLSessionDownloadDelegate

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = CFAbsoluteTimeGetCurrent()
        let update: (id: UUID, speed: Double)? = lock.withLock {
            guard let id = taskIdToItemId[downloadTask.taskIdentifier] else { return nil }
            let prevPublish = lastProgressPublish[id] ?? 0
            if now - prevPublish < 0.1 && totalBytesWritten != totalBytesExpectedToWrite {
                return nil
            }
            lastProgressPublish[id] = now

            var ewma: Double = 0
            if let prevSample = throughputByItemId[id] {
                let dt = now - prevSample.timestamp
                let dBytes = totalBytesWritten - prevSample.totalBytes
                if dt > 0.05 && dBytes >= 0 {
                    let instant = Double(dBytes) / dt
                    ewma = prevSample.ewmaBytesPerSecond > 0
                        ? (0.3 * instant + 0.7 * prevSample.ewmaBytesPerSecond)
                        : instant
                    throughputByItemId[id] = ThroughputSample(
                        timestamp: now,
                        totalBytes: totalBytesWritten,
                        ewmaBytesPerSecond: ewma
                    )
                } else {
                    ewma = prevSample.ewmaBytesPerSecond
                }
            } else {
                throughputByItemId[id] = ThroughputSample(
                    timestamp: now,
                    totalBytes: totalBytesWritten,
                    ewmaBytesPerSecond: 0
                )
            }
            return (id, ewma)
        }

        guard let update else { return }
        let ratio = totalBytesExpectedToWrite > 0
            ? min(max(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite), 0), 1)
            : 0
        let detail = Self.formatByteProgress(received: totalBytesWritten, total: totalBytesExpectedToWrite)
        let remaining = totalBytesExpectedToWrite > totalBytesWritten ? (totalBytesExpectedToWrite - totalBytesWritten) : 0
        let speedText = Self.formatSpeedAndETA(bytesPerSecond: update.speed, remainingBytes: remaining)

        // Update isolated @Observable progressStore + Combine subject ONLY — zero @Published items mutation!
        Task { @MainActor in
            self.latestByteCounts[update.id] = (totalBytesWritten, totalBytesExpectedToWrite)
            self.progressStore.update(id: update.id, progress: ratio, detail: detail, speedText: speedText)
            self.progressSubject.send((update.id, ratio))
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskId = downloadTask.taskIdentifier
        let itemId: UUID? = lock.withLock {
            pendingBackgroundDeliveries += 1
            let resolved = taskIdToItemId[taskId]
            if let resolved {
                inFlightDeliveryItemIds.insert(resolved)
            }
            return resolved
        }

        if let httpResponse = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            let errMsg = "HTTP \(httpResponse.statusCode)"
            Task { @MainActor in
                defer { self.finishBackgroundDelivery(itemId: itemId) }
                self.ensureItemsHydrated()
                self.markDownloadFailed(itemId: itemId, taskId: taskId, message: errMsg)
            }
            return
        }

        // Move synchronously before returning because URLSession deletes `location` immediately on return.
        let fileId = itemId?.uuidString ?? UUID().uuidString
        let savedURL = Self.storeDirectory.appendingPathComponent("\(fileId).download")
        let fm = FileManager.default
        do {
            if fm.fileExists(atPath: savedURL.path) {
                try fm.removeItem(at: savedURL)
            }
            try fm.moveItem(at: location, to: savedURL)
        } catch {
            let msg = error.localizedDescription
            Task { @MainActor in
                defer { self.finishBackgroundDelivery(itemId: itemId) }
                self.ensureItemsHydrated()
                self.markDownloadFailed(itemId: itemId, taskId: taskId, message: msg)
            }
            return
        }

        let resolvedName = LCModuleFormatDetector.resolveDownloadedFileName(
            response: downloadTask.response,
            originalRequest: downloadTask.originalRequest,
            localFileURL: savedURL
        )
        Task { @MainActor in
            defer { self.finishBackgroundDelivery(itemId: itemId) }
            self.ensureItemsHydrated()
            await self.handleDownloadedFile(itemId: itemId, taskId: taskId, localFileURL: savedURL, suggestedFileName: resolvedName)
        }
    }

    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsError = error as NSError
        let taskId = task.taskIdentifier
        let itemId = lock.withLock {
            let id = taskIdToItemId.removeValue(forKey: taskId)
            if let id {
                throughputByItemId.removeValue(forKey: id)
            }
            return id
        }

        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        if let resumeData = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, let itemId {
            storeResumeData(resumeData, for: itemId)
        }
        let msg = error.localizedDescription
        Task { @MainActor in
            self.ensureItemsHydrated()
            self.markDownloadFailed(itemId: itemId, taskId: taskId, message: msg)
        }
    }

    nonisolated public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.withLock {
            didReceiveBackgroundEventsFinish = true
        }
        Task { @MainActor in
            self.ensureItemsHydrated()
            self.completeBackgroundSessionIfReady()
        }
    }

    @MainActor
    private func markDownloadFailed(itemId: UUID?, taskId: Int, message: String) {
        lock.withLock {
            _ = taskIdToItemId.removeValue(forKey: taskId)
            if let itemId {
                throughputByItemId.removeValue(forKey: itemId)
            }
        }
        let idx = itemId.flatMap { id in items.firstIndex { $0.id == id } }
            ?? items.firstIndex { $0.taskIdentifier == taskId }
        guard let idx else { return }
        if case .paused = items[idx].state { return }
        let targetId = items[idx].id
        if let counts = latestByteCounts[targetId] {
            items[idx].receivedBytes = counts.received
            items[idx].totalBytes = counts.total
        }
        items[idx].state = .failed(message)
        items[idx].taskIdentifier = nil
        progressStore.updateStage(id: targetId, progress: 0, detail: message)
        persistQueue()
        postBackgroundNotificationIfNeeded(
            title: "Download Failed: \(items[idx].displayName)",
            body: message,
            itemId: targetId
        )
    }

    @MainActor
    private func enqueuePreInstallRequest(_ request: LCPendingDownloadPreInstallRequest) async {
        if pendingPreInstallRequest == nil {
            if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }) {
                items[liveIdx].state = .installing("Ready to edit…")
                progressStore.updateStage(id: request.downloadItemId, progress: 0.75, detail: "Ready to edit…")
                persistQueue()
            }
            if isQueueSheetPresented {
                isQueueSheetPresented = false
                try? await Task.sleep(for: .milliseconds(350))
            }
            pendingPreInstallRequest = request
        } else {
            pendingPreInstallQueue.append(request)
            if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }) {
                items[liveIdx].state = .installing("Waiting to edit…")
                progressStore.updateStage(id: request.downloadItemId, progress: 0.75, detail: "Waiting to edit…")
                persistQueue()
            }
        }
    }

    @MainActor
    private func presentNextPendingPreInstallIfNeeded() {
        guard pendingPreInstallRequest == nil, !pendingPreInstallQueue.isEmpty else { return }
        let next = pendingPreInstallQueue.removeFirst()
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, self.pendingPreInstallRequest == nil else {
                self?.pendingPreInstallQueue.insert(next, at: 0)
                return
            }
            if let liveIdx = self.items.firstIndex(where: { $0.id == next.downloadItemId }) {
                self.items[liveIdx].state = .installing("Ready to edit…")
                self.progressStore.updateStage(id: next.downloadItemId, progress: 0.75, detail: "Ready to edit…")
                self.persistQueue()
            }
            if self.isQueueSheetPresented {
                self.isQueueSheetPresented = false
                try? await Task.sleep(for: .milliseconds(350))
            }
            self.pendingPreInstallRequest = next
        }
    }

    @MainActor
    private func handleDownloadedFile(itemId: UUID?, taskId: Int, localFileURL: URL, suggestedFileName: String) async {
        defer { try? FileManager.default.removeItem(at: localFileURL) }
        lock.withLock {
            _ = taskIdToItemId.removeValue(forKey: taskId)
            if let itemId {
                throughputByItemId.removeValue(forKey: itemId)
            }
        }
        guard let idx = (itemId.flatMap { id in items.firstIndex { $0.id == id } } ?? items.firstIndex { $0.taskIdentifier == taskId }) else {
            return
        }
        let item = items[idx]
        removePersistedResumeData(for: item.id)

        if let counts = latestByteCounts[item.id] {
            items[idx].receivedBytes = counts.received
            items[idx].totalBytes = counts.total
        }
        items[idx].taskIdentifier = nil
        items[idx].state = .installing("Unpacking…")
        progressStore.updateStage(id: item.id, progress: 0.05, detail: "Unpacking…")
        progressSubject.send((item.id, 0.05))
        persistQueue()

        do {
            switch item.kind {
            case let .ipa(sourceURL, version, buildVersion, targetAppId, ignoreUpdateKeyAfterInstall):
                let allApps = DataManager.shared.model.apps + DataManager.shared.model.hiddenApps
                let targetRelPath = allApps.first {
                    $0.appInfo.relativeBundlePath == targetAppId || $0.appInfo.bundleIdentifier() == targetAppId
                }?.appInfo.relativeBundlePath ?? targetAppId

                let shouldEditBeforeInstall = LCUtils.appGroupUserDefault.bool(forKey: "LCEditBeforeInstall")
                if shouldEditBeforeInstall {
                    let stagedSession = try await LCAppInstaller.stageIPA(
                        at: localFileURL,
                        sourceIPAURLToDeleteOnFinish: nil,
                        progressHandler: { [weak self] fraction, label in
                            guard let self else { return }
                            self.updateInstallProgress(itemId: item.id, fraction: fraction, phase: label)
                        }
                    )
                    let originalBundleId = LCAppInfo(bundlePath: stagedSession.stagedAppURL.path)?.bundleIdentifier()
                    let request = LCPendingDownloadPreInstallRequest(
                        downloadItemId: item.id,
                        session: stagedSession,
                        originalBundleId: originalBundleId,
                        sourceURL: sourceURL,
                        sourceVersion: version,
                        sourceBuildVersion: buildVersion,
                        targetRelPath: targetRelPath,
                        ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall
                    )
                    await enqueuePreInstallRequest(request)
                    return
                }

                let outcome = try await LCAppInstaller.installIPA(
                    at: localFileURL,
                    sourceURL: sourceURL,
                    sourceVersion: version,
                    sourceBuildVersion: buildVersion,
                    preferredTargetRelativePath: targetRelPath,
                    ignoreUpdateKeyAfterInstall: ignoreUpdateKeyAfterInstall,
                    progressHandler: { [weak self] fraction, label in
                        guard let self else { return }
                        self.updateInstallProgress(itemId: item.id, fraction: fraction, phase: label)
                    }
                )
                if let liveIdx = items.firstIndex(where: { $0.id == item.id }) {
                    items[liveIdx].progress = 1.0
                    items[liveIdx].state = .completed
                    progressStore.updateStage(id: item.id, progress: 1.0, detail: "Installed")
                    progressSubject.send((item.id, 1.0))
                    persistQueue()
                    postBackgroundNotificationIfNeeded(
                        title: "Installed \(items[liveIdx].displayName)",
                        body: "Finished installing in LiveContainer.",
                        itemId: item.id
                    )
                    scheduleCompletedPillAutoDismissIfIdle()
                }
                if let warning = outcome.warningMessage {
                    showAlert(
                        title: outcome.installedApp != nil ? "Warning" : "lc.common.error".loc,
                        message: warning
                    )
                }
            case let .module(destinationFolderPath):
                updateInstallProgress(itemId: item.id, fraction: 0.1, phase: "Unpacking module…")
                let result = try await LCModuleInstallService.installDownloadedModule(
                    at: localFileURL,
                    resolvedFileName: suggestedFileName,
                    destinationFolder: URL(fileURLWithPath: destinationFolderPath, isDirectory: true),
                    progressHandler: { [weak self] prog in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.updateInstallProgress(itemId: item.id, fraction: prog.fraction, phase: prog.status)
                        }
                    }
                )
                if let liveIdx = items.firstIndex(where: { $0.id == item.id }) {
                    items[liveIdx].progress = 1.0
                    items[liveIdx].state = .completed
                    progressStore.updateStage(id: item.id, progress: 1.0, detail: "Installed")
                    progressSubject.send((item.id, 1.0))
                    persistQueue()
                    postBackgroundNotificationIfNeeded(
                        title: "Installed \(items[liveIdx].displayName)",
                        body: "Finished installing module.",
                        itemId: item.id
                    )
                    scheduleCompletedPillAutoDismissIfIdle()
                }
                if let signingWarning = result.signingWarning {
                    showAlert(title: "Warning", message: signingWarning)
                }
            }
        } catch {
            if let liveIdx = items.firstIndex(where: { $0.id == item.id }) {
                items[liveIdx].state = .failed(error.localizedDescription)
                progressStore.updateStage(id: item.id, progress: 0, detail: error.localizedDescription)
                persistQueue()
                postBackgroundNotificationIfNeeded(
                    title: "Download Failed: \(items[liveIdx].displayName)",
                    body: error.localizedDescription,
                    itemId: item.id
                )
            }
        }
    }

    @MainActor
    func finalizePendingPreInstall(_ request: LCPendingDownloadPreInstallRequest) async {
        defer {
            request.session.cleanup(deleteSourceIPA: false)
            presentNextPendingPreInstallIfNeeded()
        }
        do {
            let finalBundleId = LCAppInfo(bundlePath: request.session.stagedAppURL.path)?.bundleIdentifier()
            let didChangeBundleId: Bool = {
                guard let orig = request.originalBundleId, let updated = finalBundleId else { return false }
                return orig != updated
            }()
            let effectiveTargetRelPath = didChangeBundleId ? nil : request.targetRelPath

            let outcome = try await LCAppInstaller.finalizeStagedInstall(
                session: request.session,
                sourceURL: request.sourceURL,
                sourceVersion: request.sourceVersion,
                sourceBuildVersion: request.sourceBuildVersion,
                preferredTargetRelativePath: effectiveTargetRelPath,
                ignoreUpdateKeyAfterInstall: request.ignoreUpdateKeyAfterInstall,
                chooseAppToReplace: request.chooseAppToReplace,
                progressHandler: { [weak self] fraction, label in
                    guard let self else { return }
                    self.updateInstallProgress(itemId: request.downloadItemId, fraction: fraction, phase: label)
                }
            )

            if outcome.installedApp == nil && outcome.warningMessage == nil {
                items.removeAll { $0.id == request.downloadItemId }
                progressStore.clear(id: request.downloadItemId)
                persistQueue()
                return
            }

            if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }) {
                items[liveIdx].progress = 1.0
                items[liveIdx].state = .completed
                progressStore.updateStage(id: request.downloadItemId, progress: 1.0, detail: "Installed")
                progressSubject.send((request.downloadItemId, 1.0))
                persistQueue()
                postBackgroundNotificationIfNeeded(
                    title: "Installed \(items[liveIdx].displayName)",
                    body: "Finished installing in LiveContainer.",
                    itemId: request.downloadItemId
                )
                scheduleCompletedPillAutoDismissIfIdle()
            }
            if let warning = outcome.warningMessage {
                showAlert(
                    title: outcome.installedApp != nil ? "Warning" : "lc.common.error".loc,
                    message: warning
                )
            }
        } catch {
            if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }) {
                items[liveIdx].state = .failed(error.localizedDescription)
                progressStore.updateStage(id: request.downloadItemId, progress: 0, detail: error.localizedDescription)
                persistQueue()
                postBackgroundNotificationIfNeeded(
                    title: "Download Failed: \(items[liveIdx].displayName)",
                    body: error.localizedDescription,
                    itemId: request.downloadItemId
                )
            }
            showAlert(title: "lc.common.error".loc, message: error.localizedDescription)
        }
    }

    @MainActor
    func cancelPendingPreInstall(_ request: LCPendingDownloadPreInstallRequest) {
        if pendingPreInstallRequest?.id == request.id {
            pendingPreInstallRequest = nil
        }
        pendingPreInstallQueue.removeAll { $0.id == request.id }
        request.session.cleanup(deleteSourceIPA: true)
        if let liveIdx = items.firstIndex(where: { $0.id == request.downloadItemId }),
           case .installing = items[liveIdx].state {
            items[liveIdx].state = .failed("Installation cancelled.")
            progressStore.updateStage(id: request.downloadItemId, progress: 0, detail: "Installation cancelled.")
            persistQueue()
        }
        presentNextPendingPreInstallIfNeeded()
    }
}

public struct LCDownloadPillBar: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager

    private var summaryItem: LCDownloadTaskItem? {
        downloadManager.items.first(where: { $0.state.isActive })
            ?? downloadManager.items.first(where: { $0.state == .paused })
            ?? downloadManager.items.first
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !downloadManager.isPillDismissed, let item = summaryItem {
                LCDownloadPillContent(item: item, totalCount: downloadManager.items.count)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: downloadManager.isPillDismissed)
    }
}

private struct LCDownloadPillContent: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager
    let item: LCDownloadTaskItem
    let totalCount: Int

    private var liveProgress: Double {
        downloadManager.progressStore.progress(for: item.id)
    }

    private var subtitleText: String {
        switch item.state {
        case .downloading:
            let detail = downloadManager.progressStore.detail(for: item.id)
            let speed = downloadManager.progressStore.speedText(for: item.id)
            let base = detail.isEmpty ? item.statusText : detail
            if !speed.isEmpty {
                return "\(base) · \(speed)"
            }
            return base
        case .installing(let phase):
            let detail = downloadManager.progressStore.detail(for: item.id)
            return detail.isEmpty ? phase : detail
        default:
            return item.statusText
        }
    }

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                leadingIndicator
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.displayName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if totalCount > 1 {
                            Text("+\(totalCount - 1)")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.secondary.opacity(0.2), in: .capsule)
                        }
                    }
                    Text(subtitleText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .monospacedDigit()
                }

                Spacer(minLength: 8)

                trailingControl
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Capsule())
            .onTapGesture {
                downloadManager.isQueueSheetPresented = true
            }
            .glassEffect(.regular.interactive(), in: .capsule)
        }
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        switch item.state {
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.red)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
        case .installing, .queued:
            ProgressView()
                .controlSize(.small)
        case .downloading, .paused:
            ZStack {
                Circle()
                    .stroke(.secondary.opacity(0.25), lineWidth: 3)
                Circle()
                    .trim(from: 0, to: max(liveProgress, 0.04))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Image(systemName: item.state == .paused ? "pause" : "arrow.down")
                    .font(.caption2.bold())
            }
        }
    }

    @ViewBuilder
    private var trailingControl: some View {
        switch item.state {
        case .downloading:
            Button {
                downloadManager.pause(item)
            } label: {
                Image(systemName: "pause.fill")
                    .font(.caption.bold())
                    .padding(6)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Pause download")
        case .paused:
            Button {
                downloadManager.resume(item)
            } label: {
                Image(systemName: "play.fill")
                    .font(.caption.bold())
                    .padding(6)
            }
            .buttonStyle(.glassProminent)
            .accessibilityLabel("Resume download")
        case .queued, .installing:
            ProgressView()
                .controlSize(.small)
                .allowsHitTesting(false)
                .padding(.horizontal, 4)
        case .completed:
            Button {
                downloadManager.dismissPill(clearingCompletedOnly: true)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .padding(6)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Dismiss")
        case .failed:
            Button {
                downloadManager.dismissPill(clearingCompletedOnly: false)
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.bold())
                    .padding(6)
            }
            .buttonStyle(.glass)
            .accessibilityLabel("Dismiss")
        }
    }
}

public struct LCDownloadQueueSheet: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager
    @Environment(\.dismiss) private var dismiss

    private var hasFailedItems: Bool {
        downloadManager.items.contains { $0.state.failedMessage != nil }
    }

    private var hasFinishedItems: Bool {
        downloadManager.items.contains { $0.state.isFinished }
    }

    public var body: some View {
        NavigationStack {
            List {
                if downloadManager.items.isEmpty {
                    ContentUnavailableView(
                        "No Downloads",
                        systemImage: "arrow.down.circle",
                        description: Text("App and module downloads run in the background while you continue browsing.")
                    )
                } else {
                    ForEach(downloadManager.items) { item in
                        LCDownloadQueueRowView(item: item)
                            .swipeActions(edge: .trailing, allowsFullSwipe: item.state.isFinished) {
                                if item.state.isFinished || item.state == .paused {
                                    Button(role: .destructive) {
                                        downloadManager.removeFinishedItem(item)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                    }
                }
            }
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if hasFinishedItems {
                        Button("Clear Finished") {
                            downloadManager.clearCompleted()
                        }
                    }
                    if hasFailedItems {
                        Button("Retry Failed") {
                            downloadManager.retryAllFailed()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.common.done".loc) {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct LCDownloadQueueRowView: View {
    @EnvironmentObject private var downloadManager: LCDownloadManager
    let item: LCDownloadTaskItem

    private var liveProgress: Double {
        downloadManager.progressStore.progress(for: item.id)
    }

    private var liveDetailText: String {
        switch item.state {
        case .downloading:
            let detail = downloadManager.progressStore.detail(for: item.id)
            let speed = downloadManager.progressStore.speedText(for: item.id)
            let base = detail.isEmpty ? item.statusText : detail
            if !speed.isEmpty {
                return "\(base) · \(speed)"
            }
            return base
        case .installing(let phase):
            let detail = downloadManager.progressStore.detail(for: item.id)
            return detail.isEmpty ? phase : detail
        default:
            return item.statusText
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName)
                    .font(.headline)
                    .lineLimit(1)
                Text(liveDetailText)
                    .font(.caption)
                    .foregroundStyle(item.state.failedMessage != nil ? .red : .secondary)
                    .lineLimit(2)
                    .monospacedDigit()
                switch item.state {
                case .downloading, .paused:
                    ProgressView(value: min(max(liveProgress, 0), 1))
                case .installing, .queued:
                    ProgressView()
                        .progressViewStyle(.linear)
                case .completed, .failed:
                    EmptyView()
                }
            }
            Spacer()
            actionButtons
        }
        .padding(.vertical, 4)
        .contextMenu {
            if let errorMsg = item.state.failedMessage {
                Button("Copy Error", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = errorMsg
                }
                Button("Retry", systemImage: "arrow.clockwise") {
                    downloadManager.retry(item)
                }
            }
            if item.state.isFinished || item.state == .paused {
                Button("Delete", systemImage: "trash", role: .destructive) {
                    downloadManager.removeFinishedItem(item)
                }
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch item.state {
        case .downloading:
            HStack(spacing: 6) {
                Button {
                    downloadManager.pause(item)
                } label: {
                    Image(systemName: "pause.fill")
                }
                .buttonStyle(.glass)
                Button(role: .destructive) {
                    downloadManager.cancel(item)
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.glass)
            }
        case .paused:
            HStack(spacing: 6) {
                Button {
                    downloadManager.resume(item)
                } label: {
                    Image(systemName: "play.fill")
                }
                .buttonStyle(.glassProminent)
                Button(role: .destructive) {
                    downloadManager.cancel(item)
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.glass)
            }
        case .failed(let errorMsg):
            HStack(spacing: 6) {
                Button {
                    UIPasteboard.general.string = errorMsg
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Copy Error")
                Button("Retry") {
                    downloadManager.retry(item)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            }
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .queued, .installing:
            ProgressView()
                .controlSize(.small)
        }
    }
}
