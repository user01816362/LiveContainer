//
//  LCModuleManagementView.swift
//  LiveContainerSwiftUI
//
//  Fork-only module management workflow. Keep this separate from any upstream
//  folder view so upstream changes remain easy to merge.

import Foundation
import SwiftUI
import UniformTypeIdentifiers
import UIKit

private extension Notification.Name {
    static let lcModuleManagementDidChange = Notification.Name("LC.ModuleManagementDidChange")
}

private enum LCModuleTransferOperation: Sendable {
    case copy
    case move
}

private struct LCModuleTransferRequest: Identifiable, Sendable {
    let id = UUID()
    let sourceURL: URL
    let operation: LCModuleTransferOperation
}

private struct LCModuleInspectTarget: Identifiable, Hashable, Sendable {
    var id: String { executableURL.path }
    let executableURL: URL
    let bundleURL: URL?
    let title: String
}

private struct LCModuleBrowseTarget: Identifiable, Hashable, Sendable {
    var id: String { folderURL.path }
    let folderURL: URL
    let title: String
}

private struct LCModuleShareURL: Identifiable {
    var id: String { url.path }
    let url: URL
}

private struct LCModuleDestinationMode {
    let onClose: () -> Void
    let onSelect: (URL) -> Void
}

@MainActor
private final class LCModuleManagementContext: ObservableObject {
    @Published var draggingItemURL: URL?

    func beginDrag(_ url: URL) {
        draggingItemURL = url
    }

    func clearDrag() {
        draggingItemURL = nil
    }
}

private struct LCManagedModuleItem: Hashable, Sendable {
    let fileURL: URL
    let isFolder: Bool
    let isFramework: Bool
    let isModule: Bool
    let isEnabled: Bool

    var displayName: String {
        let name = fileURL.lastPathComponent
        return isEnabled ? name : String(name.dropLast(Self.disabledSuffix.count))
    }

    static let disabledSuffix = ".disabled"
}

private struct LCManagedModuleFolderView: View {
    private static let protectedHiddenFileNames: Set<String> = [
        "ModuleInfo.plist",
        "TweakInfo.plist",
        "ModuleLoader.dylib",
        "TweakLoader.dylib"
    ]

    @State private var baseURL: URL
    @State private var moduleItems: [LCManagedModuleItem]
    private let isRoot: Bool
    private let destinationMode: LCModuleDestinationMode?

    @EnvironmentObject private var sharedModel: SharedModel
    @EnvironmentObject private var managementContext: LCModuleManagementContext

    @State private var errorShow = false
    @State private var errorInfo = ""
    @State private var choosingModule = false
    @State private var isModuleSigning = false
    @State private var isImportingModules = false
    @State private var pendingImportSession: LCModuleInspectionSession?
    @State private var lastPresentedImportSession: LCModuleInspectionSession?
    @State private var transferRequest: LCModuleTransferRequest?
    @State private var inspectedModuleTarget: LCModuleInspectTarget?
    @State private var browsedFolderTarget: LCModuleBrowseTarget?
    @State private var sharedModuleURL: URL?
    @State private var searchText = ""
    @State private var pendingDeleteItems: [LCManagedModuleItem] = []
    @State private var showDeleteConfirmation = false

    @StateObject private var newFolderInput = InputHelper()
    @StateObject private var renameFileInput = InputHelper()
    @StateObject private var downloadUrlInput = InputHelper()

    init(baseURL: URL, isRoot: Bool, destinationMode: LCModuleDestinationMode? = nil) {
        _baseURL = State(initialValue: baseURL)
        _moduleItems = State(initialValue: Self.loadModuleItems(baseURL))
        self.isRoot = isRoot
        self.destinationMode = destinationMode
    }

    private var isDestinationMode: Bool {
        destinationMode != nil
    }

    private var trimmedSearchText: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredModuleItems: [LCManagedModuleItem] {
        guard !trimmedSearchText.isEmpty else {
            return moduleItems
        }
        return moduleItems.filter { item in
            item.displayName.localizedCaseInsensitiveContains(trimmedSearchText)
        }
    }

    private var deleteConfirmationTitle: String {
        if pendingDeleteItems.count > 1 {
            return "Delete \(pendingDeleteItems.count) Items?"
        }
        if let item = pendingDeleteItems.first {
            if item.isFolder && !item.isFramework {
                return "Delete Folder \"\(item.displayName)\"?"
            }
            return "Delete \"\(item.displayName)\"?"
        }
        return "Confirm Delete"
    }

    private var deleteConfirmationMessage: String {
        if pendingDeleteItems.count > 1 {
            let folderCount = pendingDeleteItems.filter { $0.isFolder && !$0.isFramework }.count
            if folderCount > 0 {
                return "This permanently deletes \(pendingDeleteItems.count) selected items, including \(folderCount) folder(s) and all modules inside them."
            }
            return "This permanently deletes \(pendingDeleteItems.count) selected module items."
        }
        if let item = pendingDeleteItems.first {
            if item.isFolder && !item.isFramework {
                return "This permanently deletes the folder \"\(item.displayName)\" and all modules or files inside it. This action cannot be undone."
            }
            return "This permanently removes \"\(item.displayName)\" from LiveContainer. This action cannot be undone."
        }
        return "This action cannot be undone."
    }

    var body: some View {
        List {
            if !filteredModuleItems.isEmpty {
                Section {
                    ForEach(filteredModuleItems, id: \.self) { moduleItem in
                        row(for: moduleItem)
                    }
                    .onDelete(perform: requestDeleteModuleItems)
                } footer: {
                    Text(isRoot ? "lc.moduleView.globalFolderDesc".loc : "lc.moduleView.appFolderDesc".loc)
                        .foregroundStyle(.gray)
                        .font(.system(size: 12))
                }
            }
        }
        .overlay {
            if moduleItems.isEmpty {
                ContentUnavailableView {
                    Label(
                        isRoot ? "No Modules Yet" : "Empty Folder",
                        systemImage: isRoot ? "puzzlepiece.extension" : "folder"
                    )
                } description: {
                    Text(
                        isRoot
                            ? "Import a .dylib, .framework, or .deb module, or organize modules into folders."
                            : "Import modules into this folder or create a subfolder."
                    )
                } actions: {
                    if !isDestinationMode {
                        Button {
                            choosingModule = true
                        } label: {
                            Label("lc.moduleView.importModule".loc, systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            Task { await createNewFolder() }
                        } label: {
                            Label("lc.moduleView.newFolder".loc, systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else if filteredModuleItems.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .searchable(
            text: $searchText,
            placement: isDestinationMode ? .navigationBarDrawer(displayMode: .always) : .automatic,
            prompt: "Search modules & folders"
        )
        .onAppear {
            reloadModuleItems()
            syncRootModuleFoldersIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: .lcModuleManagementDidChange)) { _ in
            reloadModuleItems()
            syncRootModuleFoldersIfNeeded()
        }
        .navigationTitle(isRoot ? "lc.tabView.modules".loc : baseURL.lastPathComponent)
        .toolbar {
            ToolbarItemGroup(placement: .topBarLeading) {
                if let destinationMode, isRoot {
                    Button("lc.common.close".loc, action: destinationMode.onClose)
                } else if isRoot && !isDestinationMode {
                    LCBuilderTopBarButton {
                        sharedModel.openBuilder(tab: .projects, projectId: nil, filePath: nil, line: nil)
                    }
                    LCLinuxTopBarButton {
                        sharedModel.openLinuxWorkspace(tab: .terminal)
                    }
                }
            }
            .visibilityPriority(.high)

            ToolbarItem(placement: .topBarTrailing) {
                if let destinationMode {
                    Button("Select Here") {
                        destinationMode.onSelect(baseURL)
                    }
                } else if !(isModuleSigning || isImportingModules) && LCSharedUtils.certificatePassword() != nil {
                    Button {
                        Task { await signAllModules() }
                    } label: {
                        Label("sign".loc, systemImage: "signature")
                    }
                }
            }

            ToolbarItem(placement: .topBarPinnedTrailing) {
                if !isDestinationMode {
                    if !(isModuleSigning || isImportingModules) {
                        Menu {
                            Button {
                                choosingModule = true
                            } label: {
                                Label("lc.moduleView.importModule".loc, systemImage: "square.and.arrow.down")
                            }

                            Button {
                                Task { await downloadModuleFromURL() }
                            } label: {
                                Label("Download from URL", systemImage: "link.badge.plus")
                            }

                            Button {
                                Task { await createNewFolder() }
                            } label: {
                                Label("lc.moduleView.newFolder".loc, systemImage: "folder.badge.plus")
                            }

                            Divider()

                            Button {
                                sharedModel.openBuilder(tab: .projects, projectId: nil, filePath: nil, line: nil)
                            } label: {
                                Label("Create Module in Builder…", systemImage: "hammer.circle")
                            }

                            Button {
                                sharedModel.openLinuxWorkspace(tab: .terminal)
                            } label: {
                                Label("Open Linux CLI…", systemImage: "terminal")
                            }
                        } label: {
                            Label("add", systemImage: "plus")
                        }
                    } else {
                        ProgressView().progressViewStyle(.circular)
                    }
                }
            }
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc) {}
        } message: {
            Text(errorInfo)
        }
        .alert(deleteConfirmationTitle, isPresented: $showDeleteConfirmation) {
            Button("lc.common.delete".loc, role: .destructive) {
                confirmDeletePendingItems()
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                pendingDeleteItems = []
            }
        } message: {
            Text(deleteConfirmationMessage)
        }
        .textFieldAlert(
            isPresented: $newFolderInput.show,
            title: "lc.common.enterNewFolderName".loc,
            text: $newFolderInput.initVal,
            placeholder: "",
            action: { newText in
                newFolderInput.close(result: newText)
            },
            actionCancel: { _ in
                newFolderInput.close(result: "")
            }
        )
        .textFieldAlert(
            isPresented: $renameFileInput.show,
            title: "lc.common.enterNewName".loc,
            text: $renameFileInput.initVal,
            placeholder: "",
            action: { newText in
                renameFileInput.close(result: newText)
            },
            actionCancel: { _ in
                renameFileInput.close(result: "")
            }
        )
        .textFieldAlert(
            isPresented: $downloadUrlInput.show,
            title: "Download Module (.dylib / .deb / .zip / .ipa)",
            text: $downloadUrlInput.initVal,
            placeholder: "https://",
            action: { newText in
                downloadUrlInput.close(result: newText)
            },
            actionCancel: { _ in
                downloadUrlInput.close(result: "")
            }
        )
        .betterFileImporter(
            isPresented: $choosingModule,
            types: [
                .dylib, .lcFramework, .zipArchive, .deb, .ipa, .tipa,
                .tarArchiveCompat, .gzArchive, .tgzArchive, .xzArchive, .bz2Archive
            ],
            multiple: true,
            callback: { urls in
                Task { await installModules(urls) }
            },
            onDismiss: {
                choosingModule = false
            }
        )
        .sheet(item: $pendingImportSession, onDismiss: {
            lastPresentedImportSession?.cleanup()
            lastPresentedImportSession = nil
            pendingImportSession?.cleanup()
            pendingImportSession = nil
        }) { session in
            LCModuleImportReviewSheet(
                session: session,
                destinationFolderURL: baseURL,
                destinationFolderName: isRoot ? "Modules" : baseURL.lastPathComponent,
                onComplete: { result in
                    lastPresentedImportSession?.cleanup()
                    lastPresentedImportSession = nil
                    pendingImportSession = nil
                    finalizeModuleImportResult(result)
                },
                onCancel: {
                    session.cleanup()
                    lastPresentedImportSession = nil
                    pendingImportSession = nil
                }
            )
        }
        .sheet(item: $transferRequest) { request in
            LCModuleDestinationView(
                onClose: {
                    transferRequest = nil
                },
                onSelect: { destinationURL in
                    performTransfer(request: request, destinationURL: destinationURL)
                }
            )
        }
        .sheet(item: Binding(
            get: { sharedModuleURL.map { LCModuleShareURL(url: $0) } },
            set: { if $0 == nil { sharedModuleURL = nil } }
        )) { item in
            ActivityViewController(activityItems: [item.url])
        }
        .navigationDestination(item: $inspectedModuleTarget) { target in
            LCBinaryInspectorView(
                binaryURL: target.executableURL,
                title: target.title,
                bundleRootURL: target.bundleURL
            )
        }
        .navigationDestination(item: $browsedFolderTarget) { target in
            LCFileExplorerView(
                root: LCFileExplorerRoot(
                    title: target.title,
                    rootURL: target.folderURL
                )
            )
        }
    }

    @ViewBuilder
    private func row(for moduleItem: LCManagedModuleItem) -> some View {
        HStack {
            Group {
                if moduleItem.isFolder && !moduleItem.isFramework {
                    NavigationLink {
                        LCManagedModuleFolderView(
                            baseURL: moduleItem.fileURL,
                            isRoot: false,
                            destinationMode: destinationMode
                        )
                        .environmentObject(managementContext)
                    } label: {
                        Label(moduleItem.displayName, systemImage: "folder.fill")
                    }
                } else if moduleItem.isFramework {
                    Button {
                        if !isDestinationMode {
                            openBinaryInspector(for: moduleItem)
                        }
                    } label: {
                        HStack {
                            Label(moduleItem.displayName, systemImage: "shippingbox.fill")
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else if moduleItem.isModule {
                    Button {
                        if !isDestinationMode {
                            openBinaryInspector(for: moduleItem)
                        }
                    } label: {
                        HStack {
                            Label(moduleItem.displayName, systemImage: "building.columns.fill")
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Label(moduleItem.displayName, systemImage: "document.fill")
                    Spacer()
                }
            }
            .opacity(moduleItem.isEnabled ? 1 : 0.4)

            if !isDestinationMode && !Self.protectedHiddenFileNames.contains(moduleItem.displayName) {
                Toggle("Enable \(moduleItem.displayName)", isOn: Binding(
                    get: { moduleItem.isEnabled },
                    set: { setModuleEnabled(moduleItem, enabled: $0) }
                ))
                .labelsHidden()
            }
        }
        .onDrag {
            managementContext.beginDrag(moduleItem.fileURL)
            return NSItemProvider(object: moduleItem.fileURL.path as NSString)
        }
        .onDrop(of: [.text], isTargeted: nil) { _ in
            dropDraggedItem(into: moduleItem)
        }
        .contextMenu {
            if !isDestinationMode {
                if moduleItem.isModule || moduleItem.isFramework {
                    Button {
                        openBinaryInspector(for: moduleItem)
                    } label: {
                        Label("Inspect & Dump Binary", systemImage: "cpu.fill")
                    }
                }

                if moduleItem.isFolder {
                    Button {
                        browsedFolderTarget = LCModuleBrowseTarget(
                            folderURL: moduleItem.fileURL,
                            title: moduleItem.displayName
                        )
                    } label: {
                        Label(moduleItem.isFramework ? "Browse Framework Files" : "Browse Folder", systemImage: "folder.fill")
                    }
                }

                if (moduleItem.isModule || moduleItem.isFramework) && LCSharedUtils.certificatePassword() != nil {
                    Button {
                        Task { await signAllModules() }
                    } label: {
                        Label("Re-sign Folder", systemImage: "signature")
                    }
                }

                if !moduleItem.isFolder {
                    Button {
                        sharedModuleURL = moduleItem.fileURL
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                }

                Divider()

                Button {
                    transferRequest = LCModuleTransferRequest(sourceURL: moduleItem.fileURL, operation: .copy)
                } label: {
                    Label("Copy to...", systemImage: "doc.on.doc")
                }

                Button {
                    transferRequest = LCModuleTransferRequest(sourceURL: moduleItem.fileURL, operation: .move)
                } label: {
                    Label("lc.common.move".loc, systemImage: "folder")
                }
            }

            Button {
                Task { await renameModuleItem(moduleItem) }
            } label: {
                Label("lc.common.rename".loc, systemImage: "pencil")
            }

            Button(role: .destructive) {
                requestDeleteModuleItem(moduleItem)
            } label: {
                Label("lc.common.delete".loc, systemImage: "trash")
            }
        }
    }

    private func openBinaryInspector(for moduleItem: LCManagedModuleItem) {
        if let execURL = LCBoundedFileReader.resolveMachOExecutableURL(for: moduleItem.fileURL) {
            inspectedModuleTarget = LCModuleInspectTarget(
                executableURL: execURL,
                bundleURL: moduleItem.isFramework ? moduleItem.fileURL : nil,
                title: moduleItem.displayName
            )
        } else {
            show("Unable to locate a valid Mach-O binary inside '\(moduleItem.displayName)'.")
        }
    }

    private func dropDraggedItem(into moduleItem: LCManagedModuleItem) -> Bool {
        guard moduleItem.isFolder && !moduleItem.isFramework,
              let sourceURL = managementContext.draggingItemURL else {
            return false
        }
        managementContext.clearDrag()
        moveModuleItem(from: sourceURL, toFolder: moduleItem.fileURL)
        return true
    }

    private func performTransfer(request: LCModuleTransferRequest, destinationURL: URL) {
        transferRequest = nil

        if request.operation == .move {
            moveModuleItem(from: request.sourceURL, toFolder: destinationURL)
        } else {
            copyModuleItem(from: request.sourceURL, toFolder: destinationURL)
        }
    }

    private func setModuleEnabled(_ moduleItem: LCManagedModuleItem, enabled: Bool) {
        guard moduleItem.isEnabled != enabled else {
            return
        }

        let newName = enabled ? moduleItem.displayName : moduleItem.displayName + LCManagedModuleItem.disabledSuffix
        let newURL = baseURL.appendingPathComponent(newName)
        do {
            try FileManager.default.moveItem(at: moduleItem.fileURL, to: newURL)
            reloadModuleItems()
            postChange()
        } catch {
            show(error)
        }
    }

    private func requestDeleteModuleItems(at offsets: IndexSet) {
        let items = offsets.compactMap { index -> LCManagedModuleItem? in
            filteredModuleItems.indices.contains(index) ? filteredModuleItems[index] : nil
        }
        guard !items.isEmpty else { return }
        pendingDeleteItems = items
        showDeleteConfirmation = true
    }

    private func requestDeleteModuleItem(_ moduleItem: LCManagedModuleItem) {
        pendingDeleteItems = [moduleItem]
        showDeleteConfirmation = true
    }

    private func confirmDeletePendingItems() {
        let itemsToDelete = pendingDeleteItems
        pendingDeleteItems = []
        guard !itemsToDelete.isEmpty else { return }

        do {
            for item in itemsToDelete {
                try FileManager.default.removeItem(at: item.fileURL)
            }
            reloadModuleItems()
            syncRootModuleFoldersIfNeeded()
            postChange()
        } catch {
            reloadModuleItems()
            syncRootModuleFoldersIfNeeded()
            postChange()
            show(error)
        }
    }

    private func renameModuleItem(_ moduleItem: LCManagedModuleItem) async {
        guard let newName = await renameFileInput.open(initVal: moduleItem.displayName), !newName.isEmpty else {
            return
        }

        let newFileName = moduleItem.isEnabled ? newName : newName + LCManagedModuleItem.disabledSuffix
        let newURL = baseURL.appendingPathComponent(newFileName)
        do {
            try FileManager.default.moveItem(at: moduleItem.fileURL, to: newURL)
            reloadModuleItems()
            syncRootModuleFoldersIfNeeded()
            postChange()
        } catch {
            show(error)
        }
    }

    private func downloadModuleFromURL() async {
        guard let rawUrlStr = await downloadUrlInput.open() else {
            return
        }
        let trimmed = rawUrlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return
        }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            show("Enter a valid http:// or https:// download URL.")
            return
        }
        LCDownloadManager.shared.enqueueModuleDownload(url: url, destinationFolder: baseURL)
    }

    private func createNewFolder() async {
        guard let name = await newFolderInput.open(), !name.isEmpty else {
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: baseURL.appendingPathComponent(name, isDirectory: true),
                withIntermediateDirectories: false
            )
            reloadModuleItems()
            syncRootModuleFoldersIfNeeded()
            postChange()
        } catch {
            show(error)
        }
    }

    private func installModules(_ urls: [URL]) async {
        guard !isImportingModules, !urls.isEmpty else {
            return
        }
        isImportingModules = true
        let tempRootPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
        defer {
            for url in urls where url.isFileURL {
                let stdPath = url.standardizedFileURL.path
                if stdPath.hasPrefix(tempRootPath) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }

        do {
            for url in urls where !url.isFileURL {
                throw "lc.moduleView.notFileError %@".localizeWithFormat(url.lastPathComponent)
            }

            let session = try await LCModuleInstallService.inspectSources(urls, destinationFolder: baseURL)
            isImportingModules = false

            if session.requiresReview {
                lastPresentedImportSession = session
                pendingImportSession = session
                return
            }

            defer { session.cleanup() }
            let selectedIDs = session.defaultSelectedIDs
            let result = try await LCModuleInstallService.installSelectedPayloads(
                from: session,
                selectedIDs: selectedIDs,
                destinationFolder: baseURL,
                conflictPolicy: .overwrite
            )
            finalizeModuleImportResult(result)
        } catch {
            isImportingModules = false
            show(error)
        }
    }

    private func finalizeModuleImportResult(_ result: LCModuleImportResult) {
        reloadModuleItems()
        syncRootModuleFoldersIfNeeded()
        postChange()
        if let signingWarning = result.signingWarning {
            show(signingWarning)
        } else if result.installedNames.isEmpty && !result.warnings.isEmpty {
            show(result.warnings.joined(separator: "\n"))
        }
    }

    private func signAllModules() async {
        isModuleSigning = true
        defer { isModuleSigning = false }
        do {
            try await LCUtils.signModules(moduleFolderUrl: baseURL, force: true) { _ in }
        } catch {
            show(error)
        }
    }

    private func moveModuleItem(from sourceURL: URL, toFolder destinationFolderURL: URL) {
        let sourceFolderURL = sourceURL.deletingLastPathComponent()
        guard sourceFolderURL != destinationFolderURL else {
            return
        }
        guard sourceURL != destinationFolderURL,
              !destinationFolderURL.path.hasPrefix(sourceURL.path + "/") else {
            show("lc.moduleView.error.cannotMoveIntoSelf".loc)
            return
        }

        let destinationURL = destinationFolderURL.appendingPathComponent(sourceURL.lastPathComponent)
        guard !FileManager.default.fileExists(atPath: destinationURL.path) else {
            show("lc.moduleView.error.destinationExists %@".localizeWithFormat(sourceURL.lastPathComponent))
            return
        }

        do {
            try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
            postChange()
            reloadModuleItems()
            syncRootModuleFoldersIfNeeded()
        } catch {
            show(error)
        }
    }

    private func copyModuleItem(from sourceURL: URL, toFolder destinationFolderURL: URL) {
        guard sourceURL != destinationFolderURL,
              !destinationFolderURL.path.hasPrefix(sourceURL.path + "/") else {
            show("lc.moduleView.error.cannotMoveIntoSelf".loc)
            return
        }

        let proposedURL = destinationFolderURL.appendingPathComponent(sourceURL.lastPathComponent)
        let destinationURL = nextAvailableCopyURL(for: proposedURL)
        do {
            try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
            postChange()
            reloadModuleItems()
        } catch {
            show(error)
        }
    }

    private func nextAvailableCopyURL(for proposedURL: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: proposedURL.path) else {
            return proposedURL
        }

        let ext = proposedURL.pathExtension
        let base = proposedURL.deletingPathExtension().lastPathComponent
        let parent = proposedURL.deletingLastPathComponent()
        var index = 2
        while true {
            let name = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            let candidate = parent.appendingPathComponent(name, isDirectory: ext.lowercased() == "framework")
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
            index += 1
        }
    }

    private func reloadModuleItems() {
        moduleItems = Self.loadModuleItems(baseURL)
    }

    private static func loadModuleItems(_ folderURL: URL) -> [LCManagedModuleItem] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folderURL.path) else {
            return []
        }

        return names.compactMap { name in
            let isEnabled = !name.hasSuffix(LCManagedModuleItem.disabledSuffix)
            let baseName = isEnabled ? name : String(name.dropLast(LCManagedModuleItem.disabledSuffix.count))
            guard !protectedHiddenFileNames.contains(name) && !protectedHiddenFileNames.contains(baseName) else {
                return nil
            }
            let fileURL = folderURL.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: fileURL.path, isDirectory: &isDirectory) else {
                return nil
            }
            return LCManagedModuleItem(
                fileURL: fileURL,
                isFolder: isDirectory.boolValue,
                isFramework: isDirectory.boolValue && baseName.hasSuffix(".framework"),
                isModule: !isDirectory.boolValue && baseName.hasSuffix(".dylib"),
                isEnabled: isEnabled
            )
        }
        .sorted {
            if $0.isFolder != $1.isFolder {
                return $0.isFolder && !$1.isFolder
            }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    private func syncRootModuleFoldersIfNeeded() {
        guard isRoot else {
            return
        }
        let folders = Self.loadModuleItems(LCPath.modulePath)
            .filter { $0.isFolder && !$0.isFramework && !Self.protectedHiddenFileNames.contains($0.displayName) }
            .map(\.displayName)
        if sharedModel.moduleFolderNames != folders {
            sharedModel.moduleFolderNames = folders
        }
    }

    private func postChange() {
        NotificationCenter.default.post(name: .lcModuleManagementDidChange, object: nil)
    }

    private func show(_ error: Error) {
        show(error.localizedDescription)
    }

    private func show(_ message: String) {
        errorInfo = message
        errorShow = true
    }
}

private struct LCModuleDestinationView: View {
    let onClose: () -> Void
    let onSelect: (URL) -> Void
    @StateObject private var managementContext = LCModuleManagementContext()

    var body: some View {
        NavigationStack {
            LCManagedModuleFolderView(
                baseURL: LCPath.modulePath,
                isRoot: true,
                destinationMode: LCModuleDestinationMode(onClose: onClose, onSelect: onSelect)
            )
            .environmentObject(managementContext)
        }
    }
}

struct LCModulesCopyDestinationView: View {
    let onClose: () -> Void
    let onCopyHere: (URL) -> Void

    var body: some View {
        LCModuleDestinationView(onClose: onClose, onSelect: onCopyHere)
    }
}

struct LCModuleManagementRootView: View {
    @StateObject private var managementContext = LCModuleManagementContext()

    var body: some View {
        LCManagedModuleFolderView(baseURL: LCPath.modulePath, isRoot: true)
            .environmentObject(managementContext)
    }
}
