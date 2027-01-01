//
//  LCAppBannerExportActions.swift
//  LiveContainerSwiftUI
//

import Foundation
import ObjectiveC
import SwiftUI
import UIKit

private enum LCExportProgressObservation {
    nonisolated(unsafe) static var key: UInt8 = 0
}

private enum LCDataImportPickerAssociation {
    nonisolated(unsafe) static var key: UInt8 = 0
}

/// Handles the data-import picker separately from the export picker. The
/// controller is the delegate of both, and an import must not be cleaned up
/// as if it were an exported file.
private final class LCDataImportPickerDelegate: NSObject, UIDocumentPickerDelegate {
    static let shared = LCDataImportPickerDelegate()

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let banner = objc_getAssociatedObject(controller, &LCDataImportPickerAssociation.key) as? LCAppBannerViewController,
              let url = urls.first else {
            return
        }
        Task { [weak banner] in
            await banner?.importDataArchive(from: url)
        }
    }
}

extension LCAppBannerViewController {
    func cloneApp() async {
        do {
            let clonedAppModel = try await createClonedAppModel()
            await MainActor.run {
                DataManager.shared.model.apps.append(clonedAppModel)
                showExportSuccess("Cloned app created.")
            }
        } catch {
            await MainActor.run {
                showError(error.localizedDescription)
            }
        }
    }

    private func createClonedAppModel() async throws -> LCAppModel {
        try await Self.cloneAppModel(from: configuration.model)
    }

    static func cloneAppModel(from model: LCAppModel) async throws -> LCAppModel {
        let appInfo = model.appInfo
        guard let sourceBundlePath = appInfo.bundlePath() else {
            throw "Unable to read app bundle path."
        }

        let isShared = model.uiIsShared
        let sourceBundleURL = URL(fileURLWithPath: sourceBundlePath, isDirectory: true)
        let targetRootURL = isShared ? LCPath.lcGroupBundlePath : LCPath.bundlePath
        let stemSource = (appInfo.bundleIdentifier() ?? appInfo.displayName() ?? "ClonedApp").sanitizeNonACSII()

        let (cloneRelativeBundlePath, destinationBundleURL) = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: targetRootURL, withIntermediateDirectories: true)

            let cloneRelativeBundlePath = Self.makeCloneRelativeBundlePath(
                stemSource: stemSource,
                targetRootURL: targetRootURL,
                fileManager: fm
            )
            let destinationBundleURL = targetRootURL.appendingPathComponent(cloneRelativeBundlePath, isDirectory: true)

            do {
                try fm.copyItem(at: sourceBundleURL, to: destinationBundleURL)
            } catch {
                throw "Failed to copy app bundle: \(error.localizedDescription)"
            }

            do {
                try Self.resetClonedAppInfo(at: destinationBundleURL, fileManager: fm)
            } catch {
                try? fm.removeItem(at: destinationBundleURL)
                throw error
            }
            return (cloneRelativeBundlePath, destinationBundleURL)
        }.value

        do {
            guard let clonedAppInfo = LCAppInfo(bundlePath: destinationBundleURL.path) else {
                throw "Failed to initialize cloned app."
            }
            clonedAppInfo.relativeBundlePath = cloneRelativeBundlePath
            clonedAppInfo.isShared = isShared
            clonedAppInfo.spoofSDKVersion = true
            clonedAppInfo.installationDate = Date.now
            try await Self.signClonedAppIfNeeded(clonedAppInfo)
            if !clonedAppInfo.is32bit,
               let bundleId = clonedAppInfo.bundleIdentifier(), !bundleId.isEmpty {
                let folderName = UUID().uuidString
                let initialContainer = LCContainer.makeNewContainer(
                    folderName: folderName,
                    name: folderName,
                    isShared: isShared
                )
                initialContainer.makeLCContainerInfoPlist(
                    appIdentifier: bundleId,
                    keychainGroupId: LCContainer.allocateKeychainGroupId()
                )
                clonedAppInfo.containers = [initialContainer]
                clonedAppInfo.dataUUID = folderName
                clonedAppInfo.save()
            }
            return LCAppModel(appInfo: clonedAppInfo, delegate: model.delegate ?? DataManager.shared.model.appModelDelegate)
        } catch {
            try? FileManager.default.removeItem(at: destinationBundleURL)
            throw error
        }
    }

    nonisolated private static func makeCloneRelativeBundlePath(stemSource: String, targetRootURL: URL, fileManager: FileManager) -> String {
        let stem = stemSource.isEmpty ? "ClonedApp" : stemSource
        let timestamp = Int(Date().timeIntervalSince1970)

        var candidate = "\(stem)_\(timestamp).app"
        var index = 2
        while fileManager.fileExists(atPath: targetRootURL.appendingPathComponent(candidate).path) {
            candidate = "\(stem)_\(timestamp)_\(index).app"
            index += 1
        }
        return candidate
    }

    nonisolated private static func resetClonedAppInfo(at clonedBundleURL: URL, fileManager: FileManager) throws {
        let lcAppInfoPath = clonedBundleURL.appendingPathComponent("LCAppInfo.plist")
        let infoPlistURL = clonedBundleURL.appendingPathComponent("Info.plist")
        if fileManager.fileExists(atPath: lcAppInfoPath.path) {
            if let lcData = try? Data(contentsOf: lcAppInfoPath),
               let lcDict = try? PropertyListSerialization.propertyList(from: lcData, format: nil) as? [String: Any],
               (lcDict["doUseLCBundleId"] as? NSNumber)?.boolValue == true,
               let originalBundleId = lcDict["LCOrignalBundleIdentifier"] as? String,
               !originalBundleId.isEmpty,
               fileManager.fileExists(atPath: infoPlistURL.path),
               let infoData = try? Data(contentsOf: infoPlistURL) {
                var format: PropertyListSerialization.PropertyListFormat = .binary
                if var infoDict = try? PropertyListSerialization.propertyList(from: infoData, format: &format) as? [String: Any] {
                    infoDict["CFBundleIdentifier"] = originalBundleId
                    let writeFormat: PropertyListSerialization.PropertyListFormat = (format == .xml) ? .xml : .binary
                    if let updatedData = try? PropertyListSerialization.data(fromPropertyList: infoDict, format: writeFormat, options: 0) {
                        try updatedData.write(to: infoPlistURL, options: .atomic)
                    }
                }
            }
            try fileManager.removeItem(at: lcAppInfoPath)
        }

        for fileName in ["LCAppIconLight.png", "LCAppIconDark.png", "LiveContainer.tmp"] {
            let fileURL = clonedBundleURL.appendingPathComponent(fileName)
            if fileManager.fileExists(atPath: fileURL.path) {
                try? fileManager.removeItem(at: fileURL)
            }
        }
    }

    private static func signClonedAppIfNeeded(_ clonedAppInfo: LCAppInfo) async throws {
        let (signSuccess, signError) = await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, String?), Never>) in
            clonedAppInfo.patchExecAndSignIfNeed(completionHandler: { success, error in
                continuation.resume(returning: (success, error))
            }, progressHandler: { _ in
            }, forceSign: false)
        }
        if let signError, !signSuccess {
            throw signError.loc
        }
    }

    func exportIPA(includeData: Bool) async {
        let progress = Progress(totalUnitCount: 1)
        beginExport(progress)
        do {
            let exportURL = try await createExportIPA(includeData: includeData, progress: progress)
            await MainActor.run {
                presentExportShareSheet(for: exportURL)
            }
        } catch {
            await MainActor.run {
                showError(error.localizedDescription)
            }
        }
        endExport()
    }

    func openStandaloneIPAEditor() async {
        let appInfo = configuration.model.appInfo
        guard let bundlePath = appInfo.bundlePath() else {
            await MainActor.run { showError("Unable to read app bundle path.") }
            return
        }
        let displayName = appInfo.displayName()
        let moduleFolder = appInfo.moduleFolder

        do {
            let session = try await LCPackageStagingManager.stageInstalledApp(
                bundlePath: bundlePath,
                displayName: displayName,
                moduleFolder: moduleFolder
            )
            await MainActor.run {
                guard presentedViewController == nil else {
                    session.cleanup()
                    return
                }
                let editorView = LCPackageEditorView(
                    session: session,
                    onCancel: { [weak self] in
                        self?.dismiss(animated: true)
                    },
                    onStandaloneExportReady: { [weak self] ipaURL in
                        self?.dismiss(animated: true) {
                            guard let self else {
                                try? FileManager.default.removeItem(at: ipaURL.deletingLastPathComponent())
                                return
                            }
                            self.presentExportShareSheet(for: ipaURL)
                        }
                    }
                )
                let controller = UIHostingController(
                    rootView: editorView
                        .scrollEdgeEffectStyle(.soft, for: .top)
                )
                controller.modalPresentationStyle = .formSheet
                present(controller, animated: true)
            }
        } catch {
            await MainActor.run {
                showError(error.localizedDescription)
            }
        }
    }

    /// One container exports immediately. Several become a submenu, because
    /// exporting whichever container happens to be selected is not a choice.
    func exportDataMenu() -> UIMenuElement {
        let containers = configuration.model.uiContainers
        let action = { (container: LCContainer) -> UIAction in
            UIAction(title: container.name) { [weak self] _ in
                Task { [weak self] in
                    await self?.exportData(of: container)
                }
            }
        }
        if containers.count == 1, let only = containers.first {
            return UIAction(
                title: "Export Data",
                image: UIImage(systemName: "folder.fill")
            ) { [weak self] _ in
                Task { [weak self] in
                    await self?.exportData(of: only)
                }
            }
        }
        return UIMenu(
            title: "Export Data",
            image: UIImage(systemName: "folder.fill"),
            children: containers.map(action)
        )
    }

    func exportData() async {
        guard let container = configuration.model.uiSelectedContainer else {
            await MainActor.run {
                showError("Select a container before exporting data.")
            }
            return
        }
        await exportData(of: container)
    }

    func exportData(of container: LCContainer) async {
        let progress = Progress(totalUnitCount: 1)
        beginExport(progress)
        do {
            let exportURL = try await createDataArchive(of: container, progress: progress)
            await MainActor.run {
                presentExportShareSheet(for: exportURL)
            }
        } catch {
            await MainActor.run {
                showError(error.localizedDescription)
            }
        }
        endExport()
    }

    func openDylibAndFrameworkExportSelection() {
        guard let bundlePath = configuration.model.appInfo.bundlePath() else {
            showError("Unable to read app bundle path.")
            return
        }

        Task { [weak self] in
            do {
                let items = try await Task.detached(priority: .userInitiated) {
                    try lcListExportableBinaries(bundlePath: bundlePath)
                }.value
                await MainActor.run {
                    self?.presentBinaryExportSelection(items: items)
                }
            } catch {
                await MainActor.run {
                    self?.showError(error.localizedDescription)
                }
            }
        }
    }

    @MainActor
    private func presentBinaryExportSelection(items: [AppBinaryExportItem]) {
        guard presentedViewController == nil else {
            return
        }

        let controller = UIHostingController(
            rootView: LCAppBinaryExportView(
                items: items,
                onCancel: { [weak self] in
                    self?.dismiss(animated: true)
                },
                onExport: { [weak self] selectedItems in
                    self?.dismiss(animated: true) {
                        Task { [weak self] in
                            await self?.exportSelectedDylibsAndFrameworks(selectedItems: selectedItems)
                        }
                    }
                },
                onCopyToModules: { [weak self] selectedItems in
                    self?.dismiss(animated: true) {
                        self?.presentCopyToModulesDestination(selectedItems: selectedItems)
                    }
                }
            )
            .scrollEdgeEffectStyle(.soft, for: .top)
        )
        controller.modalPresentationStyle = .formSheet
        present(controller, animated: true)
    }

    private func exportSelectedDylibsAndFrameworks(selectedItems: [AppBinaryExportItem]) async {
        let progress = Progress(totalUnitCount: 1)
        beginExport(progress)
        do {
            guard !selectedItems.isEmpty else {
                throw "Select at least one item to export."
            }
            let archiveURL = try await createSelectedBinaryArchive(selectedItems: selectedItems, progress: progress)
            await MainActor.run {
                presentExportShareSheet(for: archiveURL)
            }
        } catch {
            await MainActor.run {
                showError(error.localizedDescription)
            }
        }
        endExport()
    }

    /// Shows export progress on the banner and keeps it current while the
    /// archive is written. The writer reports bytes on a background queue.
    private func beginExport(_ progress: Progress) {
        let model = configuration.model
        let generation = UUID()
        exportGeneration = generation
        model.isExporting = true
        model.exportProgress = 0
        let observation = progress.observe(\.fractionCompleted) { [weak model] progress, _ in
            let fraction = progress.fractionCompleted
            Task { @MainActor [weak self, weak model] in
                // The writer reports from a background queue. An update that
                // lands after the export finished belongs to nobody.
                guard let self, self.exportGeneration == generation else { return }
                model?.exportProgress = fraction
            }
        }
        objc_setAssociatedObject(progress, &LCExportProgressObservation.key, observation, .OBJC_ASSOCIATION_RETAIN)
    }

    private func endExport() {
        exportGeneration = nil
        let model = configuration.model
        model.isExporting = false
        model.exportProgress = 0
    }

    /// Bytes the writer will copy. The total is what makes the progress a
    /// fraction instead of an unbounded count.
    nonisolated private static func archiveByteCount(_ mappings: [[String: Any]]) -> Int64 {
        var total: Int64 = 0
        for mapping in mappings {
            guard let path = mapping["sourcePath"] as? String else { continue }
            let excluded = Set(mapping["excludedNames"] as? [String] ?? [])
            total += directoryByteCount(URL(fileURLWithPath: path), excluded: excluded)
        }
        return max(total, 1)
    }

    nonisolated private static func directoryByteCount(_ url: URL, excluded: Set<String>) -> Int64 {
        // Count only what the writer copies: regular files, not symlinks,
        // .DS_Store, __MACOSX or AppleDouble resource forks. Counting those
        // leaves the bar short of 100% for the whole archive.
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
        guard isDirectory.boolValue else {
            return fileSize(url)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let name = file.lastPathComponent
            if name == "__MACOSX" || name.hasPrefix("._") || excluded.contains(name) {
                enumerator.skipDescendants()
                continue
            }
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    nonisolated private static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values?.isSymbolicLink != true, values?.isRegularFile == true else { return 0 }
        return Int64(values?.fileSize ?? 0)
    }

    @MainActor
    private func presentCopyToModulesDestination(selectedItems: [AppBinaryExportItem]) {
        guard !selectedItems.isEmpty else {
            showError("Select at least one item first.")
            return
        }

        let controller = UIHostingController(
            rootView: LCModulesCopyDestinationView(
                onClose: { [weak self] in
                    self?.dismiss(animated: true)
                },
                onCopyHere: { [weak self] destinationURL in
                    Task { [weak self] in
                        await self?.copySelectedToModules(selectedItems: selectedItems, destinationFolderURL: destinationURL)
                    }
                }
            )
            .scrollEdgeEffectStyle(.soft, for: .top)
            .environmentObject(DataManager.shared.model)
        )
        controller.modalPresentationStyle = .formSheet
        present(controller, animated: true)
    }

    private func copySelectedToModules(selectedItems: [AppBinaryExportItem], destinationFolderURL: URL) async {
        do {
            let copiedURLs = try await Task.detached(priority: .userInitiated) {
                try Self.copySelectedBinaryItems(selectedItems: selectedItems, to: destinationFolderURL)
            }.value
            let patchWarnings = try await LCModuleInstallService.patchAndSignCopiedModules(at: copiedURLs, in: destinationFolderURL)
            await MainActor.run {
                dismiss(animated: true) {
                    if let firstWarning = patchWarnings.first {
                        self.showExportSuccess("Copied \(copiedURLs.count) item(s) to \(destinationFolderURL.lastPathComponent) (warning: \(firstWarning)).")
                    } else {
                        self.showExportSuccess("Copied \(copiedURLs.count) item(s) to \(destinationFolderURL.lastPathComponent).")
                    }
                }
            }
        } catch {
            await MainActor.run {
                showError(error.localizedDescription)
            }
        }
    }

    nonisolated private static func copySelectedBinaryItems(selectedItems: [AppBinaryExportItem], to destinationFolderURL: URL) throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: destinationFolderURL, withIntermediateDirectories: true)

        var copiedURLs: [URL] = []
        for item in selectedItems {
            let proposedURL = destinationFolderURL.appendingPathComponent(item.url.lastPathComponent, isDirectory: item.kind == .framework)
            let destinationURL = nextAvailableCopyURL(for: proposedURL)
            try fm.copyItem(at: item.url, to: destinationURL)
            copiedURLs.append(destinationURL)
        }
        return copiedURLs
    }

    nonisolated private static func nextAvailableCopyURL(for proposedURL: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: proposedURL.path) {
            return proposedURL
        }

        let pathExtension = proposedURL.pathExtension
        let baseName = proposedURL.deletingPathExtension().lastPathComponent
        let parentURL = proposedURL.deletingLastPathComponent()

        var index = 2
        while true {
            let candidateName = pathExtension.isEmpty
                ? "\(baseName)-\(index)"
                : "\(baseName)-\(index).\(pathExtension)"
            let candidateURL = parentURL.appendingPathComponent(candidateName, isDirectory: pathExtension == "framework")
            if !fm.fileExists(atPath: candidateURL.path) {
                return candidateURL
            }
            index += 1
        }
    }

    private func createExportIPA(includeData: Bool, progress: Progress) async throws -> URL {
        let model = configuration.model
        var containerDataURL: URL? = nil
        var containerHasBookmark = false
        if includeData {
            guard let container = model.uiSelectedContainer else {
                throw "Select a container before exporting app data."
            }
            if container.storageBookMark != nil && container.resolvedContainerURL == nil {
                throw container.bookmarkResolved
                    ? "lc.container.externalStorageUnavailable".loc
                    : "lc.container.bookmarkResolveInProgress".loc
            }
            containerDataURL = container.containerURL
            containerHasBookmark = (container.storageBookMark != nil)
        }
        return try await Self.exportIPAArchive(
            for: model,
            containerURL: containerDataURL,
            containerNeedsSecurityScope: containerHasBookmark,
            includeData: includeData,
            progress: progress
        )
    }

    static func exportIPAArchive(
        for model: LCAppModel,
        containerURL: URL?,
        containerNeedsSecurityScope: Bool,
        includeData: Bool,
        destinationDirectory: URL? = nil,
        progress: Progress? = nil
    ) async throws -> URL {
        let appInfo = model.appInfo
        guard let bundlePath = appInfo.bundlePath() else {
            throw "Unable to read app bundle path."
        }
        if includeData && containerURL == nil {
            throw "Select a container before exporting app data."
        }
        let appName = Self.sanitizedFileStem(appInfo.displayName() ?? "App")
        let fallbackExecStem = Self.sanitizedFileStem(appInfo.info()?["CFBundleExecutable"] as? String ?? appName)

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let stagingRoot = fm.temporaryDirectory.appendingPathComponent("LCAppExport-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: stagingRoot) }
            try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)

            let sourceAppURL = URL(fileURLWithPath: bundlePath, isDirectory: true)
            let rawExecName = Self.readExecutableName(at: sourceAppURL) ?? fallbackExecStem
            let cleanBundleStem = Self.sanitizedFileStem(rawExecName)
            let stagedAppURL = stagingRoot.appendingPathComponent("\(cleanBundleStem).app", isDirectory: true)
            try fm.copyItem(at: sourceAppURL, to: stagedAppURL)

            // Restore original bundle ID if spoofed, remove LC-internal metadata/user data,
            // and unpatch Mach-O executables back to standard MH_EXECUTE for portability.
            try lcSanitizeStagedAppBundle(at: stagedAppURL, unpatchExecutables: true, fileManager: fm)

            var mappings: [[String: Any]] = [[
                "sourcePath": stagedAppURL.path,
                "archivePrefix": "Payload/\(cleanBundleStem).app",
                "skipSymlinks": false
            ]]

            if includeData, let dataURL = containerURL {
                if containerNeedsSecurityScope && !dataURL.startAccessingSecurityScopedResource() {
                    throw "Unable to access selected external container."
                }
                defer {
                    if containerNeedsSecurityScope {
                        dataURL.stopAccessingSecurityScopedResource()
                    }
                }
                var dataIsDir: ObjCBool = false
                guard fm.fileExists(atPath: dataURL.path, isDirectory: &dataIsDir), dataIsDir.boolValue else {
                    throw "Selected container data does not exist."
                }
                mappings.append([
                    "sourcePath": dataURL.path,
                    "archivePrefix": "LCContainerData",
                    "skipSymlinks": true,
                    "excludedNames": [".lc_profile_telemetry.plist", "tmp"]
                ])
            }

            let fileName = includeData ? "\(appName)-with-data.ipa" : "\(appName).ipa"
            let exportURL = try Self.makeExportOutputURL(fileName: fileName, destinationDirectory: destinationDirectory, fileManager: fm)
            if let progress {
                progress.totalUnitCount = Self.archiveByteCount(mappings)
                progress.completedUnitCount = 0
            }
            if let archiveError = LCCreateZipArchiveWithProgress(exportURL.path, mappings, progress) {
                throw archiveError
            }
            return exportURL
        }.value
    }

    func presentDataImportPicker() {
        guard presentedViewController == nil else { return }
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.zip],
            asCopy: true
        )
        picker.delegate = LCDataImportPickerDelegate.shared
        picker.allowsMultipleSelection = false
        objc_setAssociatedObject(
            picker,
            &LCDataImportPickerAssociation.key,
            self,
            .OBJC_ASSOCIATION_ASSIGN
        )
        present(picker, animated: true)
    }

    func importDataArchive(from url: URL) async {
        let progress = Progress(totalUnitCount: 1)
        beginExport(progress)
        do {
            let name = try await Self.importDataArchive(
                from: url,
                into: configuration.model,
                progress: progress
            )
            await MainActor.run {
                showExportSuccess("Imported container \"\(name)\".")
            }
        } catch {
            await MainActor.run {
                showError(error.localizedDescription)
            }
        }
        endExport()
    }

    /// Restores an exported data archive into a new container. The archive is
    /// never merged into an existing container, so an import cannot overwrite
    /// data the user did not choose to replace.
    static func importDataArchive(
        from url: URL,
        into model: LCAppModel,
        progress: Progress? = nil
    ) async throws -> String {
        guard model.uiContainers.count < SharedModel.keychainAccessGroupCount else {
            throw "This app already has the maximum number of containers."
        }
        guard let bundleIdentifier = model.appInfo.bundleIdentifier(), !bundleIdentifier.isEmpty else {
            throw "Unable to read the app's bundle identifier."
        }
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let folderName = UUID().uuidString
        let destination = model.uiIsShared
            ? LCPath.lcGroupDataPath.appendingPathComponent(folderName, isDirectory: true)
            : LCPath.dataPath.appendingPathComponent(folderName, isDirectory: true)

        let displayName = try await Task.detached(priority: .userInitiated) { () -> String in
            let fm = FileManager.default
            let staging = fm.temporaryDirectory
                .appendingPathComponent("LCDataImport-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: staging) }
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)

            let limits = Progress(totalUnitCount: 1)
            if let extractError = LCExtractArchiveAtPathWithLimits(
                url.path,
                staging.path,
                [.skipUnsafeLinks, .stripLeadingSlashes, .normalizePermissions, .rejectDuplicatePaths],
                8 * 1024 * 1024 * 1024,
                200_000,
                limits
            ) {
                throw extractError
            }

            let entries = try fm.contentsOfDirectory(
                at: staging,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )
            guard !entries.isEmpty else {
                throw "The archive does not contain any container data."
            }
            // A container that holds only Documents/ is still a container.
            // Unwrap a single directory only when it, and not the archive
            // root, is the one that actually looks like a container.
            let source: URL
            if entries.count == 1,
               (try? entries[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               Self.looksLikeContainer(entries[0], fileManager: fm),
               !Self.looksLikeContainer(staging, fileManager: fm) {
                source = entries[0]
            } else {
                source = staging
            }

            try fm.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            do {
                try fm.copyItem(at: source, to: destination)
            } catch {
                try? fm.removeItem(at: destination)
                throw error
            }

            let plistURL = destination.appendingPathComponent("LCContainerInfo.plist")
            if let data = try? Data(contentsOf: plistURL),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let stored = plist["name"] as? String,
               !stored.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return stored
            }
            return "Imported Data"
        }.value

        let container = LCContainer.makeNewContainer(
            folderName: folderName,
            name: displayName,
            isShared: model.uiIsShared
        )
        let group = LCContainer.allocateKeychainGroupId(excluding: model.uiContainers)
        container.makeLCContainerInfoPlist(appIdentifier: bundleIdentifier, keychainGroupId: group)

        model.uiContainers.append(container)
        if model.uiSelectedContainer == nil {
            model.uiSelectedContainer = container
        }
        if model.uiDefaultDataFolder == nil {
            model.uiDefaultDataFolder = folderName
            model.appInfo.dataUUID = folderName
        }
        model.appInfo.containers = model.uiContainers
        if !model.uiIsShared && !DataManager.shared.model.appDataFolderNames.contains(folderName) {
            DataManager.shared.model.appDataFolderNames.append(folderName)
        }
        if let relativeBundlePath = model.appInfo.relativeBundlePath {
            LCAppStorageSizeStore.shared.invalidateApp(
                relativeBundlePath: relativeBundlePath,
                includeBundle: false
            )
        }
        progress?.completedUnitCount = progress?.totalUnitCount ?? 1
        return displayName
    }

    nonisolated private static func looksLikeContainer(_ url: URL, fileManager: FileManager) -> Bool {
        let markers = ["LCContainerInfo.plist", "Documents", "Library"]
        return markers.contains { fileManager.fileExists(atPath: url.appendingPathComponent($0).path) }
    }

    private func createDataArchive(of container: LCContainer, progress: Progress) async throws -> URL {
        if container.storageBookMark != nil && container.resolvedContainerURL == nil {
            throw container.bookmarkResolved
                ? "lc.container.externalStorageUnavailable".loc
                : "lc.container.bookmarkResolveInProgress".loc
        }
        return try await Self.exportDataArchive(
            appDisplayName: configuration.model.appInfo.displayName() ?? "App",
            containerName: container.name,
            containerURL: container.containerURL,
            needsSecurityScope: container.storageBookMark != nil,
            progress: progress
        )
    }

    static func exportDataArchive(
        appDisplayName: String,
        containerName rawContainerName: String,
        containerURL: URL,
        needsSecurityScope: Bool,
        destinationDirectory: URL? = nil,
        progress: Progress? = nil
    ) async throws -> URL {
        let appName = Self.sanitizedFileStem(appDisplayName)
        let containerName = Self.sanitizedFileStem(rawContainerName)

        return try await Task.detached(priority: .userInitiated) {
            if needsSecurityScope && !containerURL.startAccessingSecurityScopedResource() {
                throw "Unable to access selected external container."
            }
            defer {
                if needsSecurityScope {
                    containerURL.stopAccessingSecurityScopedResource()
                }
            }

            let fm = FileManager.default
            var sourceIsDirectory: ObjCBool = false
            guard fm.fileExists(atPath: containerURL.path, isDirectory: &sourceIsDirectory), sourceIsDirectory.boolValue else {
                throw "Selected container path is not a directory."
            }

            let exportURL = try Self.makeExportOutputURL(
                fileName: "\(appName)-\(containerName)-data.zip",
                destinationDirectory: destinationDirectory,
                fileManager: fm
            )
            let mappings: [[String: Any]] = [[
                "sourcePath": containerURL.path,
                "archivePrefix": "",
                "skipSymlinks": true,
                "excludedNames": [".lc_profile_telemetry.plist", "tmp"]
            ]]
            if let progress {
                progress.totalUnitCount = Self.archiveByteCount(mappings)
                progress.completedUnitCount = 0
            }
            if let archiveError = LCCreateZipArchiveWithProgress(exportURL.path, mappings, progress) {
                throw archiveError
            }
            return exportURL
        }.value
    }

    private func createSelectedBinaryArchive(selectedItems: [AppBinaryExportItem], progress: Progress) async throws -> URL {
        try await Self.exportBinaryArchive(for: configuration.model, selectedItems: selectedItems, progress: progress)
    }

    static func exportBinaryArchive(
        for model: LCAppModel,
        selectedItems: [AppBinaryExportItem],
        destinationDirectory: URL? = nil,
        progress: Progress? = nil
    ) async throws -> URL {
        let appInfo = model.appInfo
        guard appInfo.bundlePath() != nil else {
            throw "Unable to read app bundle path."
        }
        let appName = Self.sanitizedFileStem(appInfo.displayName() ?? "App")

        return try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let stagingRoot = fm.temporaryDirectory.appendingPathComponent("LCBinaryExport-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: stagingRoot) }

            let contentRoot = stagingRoot.appendingPathComponent("\(appName)-dylibs-frameworks", isDirectory: true)
            try fm.createDirectory(at: contentRoot, withIntermediateDirectories: true)

            for item in selectedItems {
                let destinationURL = contentRoot.appendingPathComponent(item.relativePath, isDirectory: item.kind == .framework)
                try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? fm.removeItem(at: destinationURL)
                try fm.copyItem(at: item.url, to: destinationURL)
            }

            let archiveURL = try Self.makeExportOutputURL(
                fileName: "\(appName)-dylibs-frameworks.zip",
                destinationDirectory: destinationDirectory,
                fileManager: fm
            )
            let mappings: [[String: Any]] = [[
                "sourcePath": contentRoot.path,
                "archivePrefix": "",
                "skipSymlinks": false
            ]]
            if let progress {
                progress.totalUnitCount = Self.archiveByteCount(mappings)
                progress.completedUnitCount = 0
            }
            if let archiveError = LCCreateZipArchiveWithProgress(archiveURL.path, mappings, progress) {
                throw archiveError
            }
            return archiveURL
        }.value
    }

    nonisolated private static func makeExportOutputURL(
        fileName: String,
        destinationDirectory: URL?,
        fileManager: FileManager
    ) throws -> URL {
        if let destinationDirectory {
            try fileManager.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
            return Self.nextAvailableCopyURL(for: destinationDirectory.appendingPathComponent(fileName))
        }
        return try Self.makeScopedExportArtifactURL(fileName: fileName, fileManager: fileManager)
    }

    nonisolated private static func makeScopedExportArtifactURL(fileName: String, fileManager: FileManager) throws -> URL {
        let baseDir = try lcEnsureExportArtifactDirectory(fileManager: fileManager)
        let scopedDir = baseDir.appendingPathComponent("Export-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: scopedDir, withIntermediateDirectories: true)
        return scopedDir.appendingPathComponent(fileName)
    }

    nonisolated private static func readExecutableName(at appBundleURL: URL) -> String? {
        let infoURL = appBundleURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let name = dict["CFBundleExecutable"] as? String,
              !name.isEmpty else {
            return nil
        }
        return name
    }

    @MainActor
    private func presentExportShareSheet(for fileURL: URL) {
        let activityController = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        if let popover = activityController.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        activityController.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
        }
        present(activityController, animated: true)
    }

    @MainActor
    private func showExportSuccess(_ message: String) {
        guard viewIfLoaded?.window != nil else {
            return
        }
        let alert = UIAlertController(title: "lc.common.success".loc, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "lc.common.ok".loc, style: .default))
        present(alert, animated: true)
    }

    nonisolated private static func sanitizedFileStem(_ value: String) -> String {
        let invalidCharacters = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.controlCharacters)
        let cleaned = value
            .components(separatedBy: invalidCharacters)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." {
            return "Export"
        }
        return String(cleaned.prefix(80))
    }
}
