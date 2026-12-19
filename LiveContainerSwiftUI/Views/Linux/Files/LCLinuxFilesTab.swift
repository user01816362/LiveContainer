//
//  LCLinuxFilesTab.swift
//  LiveContainerSwiftUI
//
//  Dual-mode Files tab for LiveContainer's Linux Workspace:
//  1) Linux OS (`/`): full guest OS filesystem browser with clickable path
//     breadcrumbs, search, New File/Folder, Rename, Delete, Share/Export,
//     and inline `LCStudioCodeEditorView` sheet.
//  2) Shared Folders: 1-tap switcher for `LinuxShared`, `StudioProjects`,
//     `Dumps`, and `Modules` rendered directly via `LCFileExplorerView`.
//

import SwiftUI
import UIKit

private enum LCLinuxFilesMode: String, CaseIterable, Identifiable {
    case guestOS = "Linux OS (/)"
    case sharedFolders = "Shared"
    var id: String { rawValue }
}

private enum LCLinuxSharedFolderTarget: String, CaseIterable, Identifiable {
    case linuxShared = "LinuxShared"
    case studioProjects = "StudioProjects"
    case dumps = "Dumps"
    case modules = "Modules"

    var id: String { rawValue }

    var title: String { rawValue }

    var systemImage: String {
        switch self {
        case .linuxShared: return "folder.badge.gearshape"
        case .studioProjects: return "hammer"
        case .dumps: return "cpu"
        case .modules: return "shippingbox"
        }
    }

    var url: URL {
        switch self {
        case .linuxShared: return LCPath.linuxSharedPath
        case .studioProjects: return LCPath.studioProjectsPath
        case .dumps: return LCPath.dumpsPath
        case .modules: return LCPath.modulePath
        }
    }
}

private struct LCLinuxGuestEditorDocument: Identifiable {
    let id = UUID()
    let path: String
    let name: String
    let initialText: String
}

private struct LCLinuxExportedFileItem: Identifiable {
    let id = UUID()
    let url: URL
    let tempDirectory: URL
}

struct LCLinuxFilesTab: View {
    let onOpenInTerminal: (String) -> Void
    let onOpenSystems: () -> Void
    let onDismissHub: () -> Void

    private let linuxManager = LCLinuxWorkspaceManager.shared

    @State private var mode: LCLinuxFilesMode = .guestOS
    @State private var selectedSharedFolder: LCLinuxSharedFolderTarget = .linuxShared

    // Guest OS filesystem state
    @State private var currentPath: String = "/"
    @State private var entries: [LCLinuxGuestFileEntry] = []
    @State private var isLoading = false
    @State private var searchQuery = ""
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var statusToast: String?

    // Modals & Alerts
    @State private var showNewFileAlert = false
    @State private var newFileName = ""
    @State private var showNewFolderAlert = false
    @State private var newFolderName = ""
    @State private var pendingRenameEntry: LCLinuxGuestFileEntry?
    @State private var renameText = ""
    @State private var pendingDeleteEntry: LCLinuxGuestFileEntry?
    @State private var activeEditorDoc: LCLinuxGuestEditorDocument?
    @State private var shareItem: LCLinuxExportedFileItem?
    @State private var activeExportTempDir: URL?

    private var selectedOrFirstContainer: LCLinuxContainerRecord? {
        if let active = linuxManager.activeContainer {
            return active
        }
        if let selectedId = linuxManager.selectedContainerId,
           let match = linuxManager.containers.first(where: { $0.id == selectedId }) {
            return match
        }
        return linuxManager.containers.first
    }

    private var isRuntimeTransitioning: Bool {
        if linuxManager.isOperating { return true }
        switch linuxManager.runtimeState {
        case .booting, .stopping, .provisioning:
            return true
        case .stopped, .running, .failed:
            return false
        }
    }

    private var filteredEntries: [LCLinuxGuestFileEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = q.isEmpty
            ? entries
            : entries.filter { $0.name.localizedCaseInsensitiveContains(q) }
        return base.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private var breadcrumbSegments: [(label: String, path: String)] {
        var result: [(String, String)] = [("/", "/")]
        let parts = currentPath.split(separator: "/", omittingEmptySubsequences: true)
        var running = ""
        for part in parts {
            running += "/\(part)"
            result.append((String(part), running))
        }
        return result
    }

    var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case .guestOS:
                    guestOSBrowser
                case .sharedFolders:
                    sharedFoldersBrowser
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onDismissHub) {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close Linux Workspace")
                }

                ToolbarItem(placement: .principal) {
                    Picker("Files Source", selection: $mode) {
                        ForEach(LCLinuxFilesMode.allCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 230)
                }
            }
            .overlay(alignment: .bottom) {
                if let statusToast {
                    Text(statusToast)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.bottom, 12)
                        .transition(.opacity)
                }
            }
            .task(id: statusToast) {
                guard statusToast != nil else { return }
                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled else { return }
                statusToast = nil
            }
            .alert("Files", item: $actionError) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0) }
        }
    }

    // MARK: - Guest OS Filesystem Browser

    @ViewBuilder
    private var guestOSBrowser: some View {
        if !linuxManager.isRunning && linuxManager.containers.isEmpty {
            ContentUnavailableView {
                Label("No Linux OS Installed", systemImage: "folder.badge.questionmark")
            } description: {
                Text("Install an optional Linux system in the Systems tab to browse and edit guest files.")
            } actions: {
                Button("Download an OS", action: onOpenSystems)
                    .buttonStyle(.borderedProminent)
            }
        } else if !linuxManager.isRunning {
            stoppedGuestView
        } else {
            VStack(spacing: 0) {
                breadcrumbBar

                List {
                    if isLoading && entries.isEmpty {
                        Section {
                            HStack {
                                Spacer()
                                ProgressView("Reading \(currentPath)…")
                                Spacer()
                            }
                            .padding(.vertical, 24)
                        }
                    } else if let loadError {
                        Section {
                            ContentUnavailableView {
                                Label("Cannot Read Directory", systemImage: "exclamationmark.triangle")
                            } description: {
                                Text(loadError)
                            } actions: {
                                if !linuxManager.isRunning, let container = linuxManager.containers.first {
                                    Button("Boot \(container.name)") {
                                        Task {
                                            do {
                                                try await linuxManager.startOS(containerId: container.id)
                                                await reloadGuestDirectory()
                                            } catch {
                                                actionError = error.localizedDescription
                                            }
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                } else {
                                    Button("Retry") {
                                        Task { await reloadGuestDirectory() }
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .listRowBackground(Color.clear)
                        }
                    } else if filteredEntries.isEmpty {
                        Section {
                            ContentUnavailableView(
                                searchQuery.isEmpty ? "Empty Directory" : "No Matches",
                                systemImage: "folder",
                                description: Text(searchQuery.isEmpty ? "No files inside \(currentPath)." : "No items match \"\(searchQuery)\".")
                            )
                            .frame(maxWidth: .infinity)
                            .listRowBackground(Color.clear)
                        }
                    } else {
                        Section {
                            ForEach(filteredEntries) { entry in
                                guestEntryRow(entry)
                            }
                        } footer: {
                            Text("\(filteredEntries.count) item\(filteredEntries.count == 1 ? "" : "s") in \(currentPath)")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $searchQuery, prompt: "Filter Linux files")
                .refreshable {
                    await reloadGuestDirectory()
                }
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        onOpenInTerminal(currentPath)
                    } label: {
                        Image(systemName: "terminal")
                    }
                    .accessibilityLabel("Open Directory in Terminal")

                    Menu {
                        Button("New File…", systemImage: "doc.badge.plus") {
                            newFileName = ""
                            showNewFileAlert = true
                        }
                        Button("New Folder…", systemImage: "folder.badge.plus") {
                            newFolderName = ""
                            showNewFolderAlert = true
                        }
                        Divider()
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            Task { await reloadGuestDirectory() }
                        }
                        if currentPath != "/" {
                            Button("Go Up One Level", systemImage: "arrow.up.to.line") {
                                navigateTo(parentPath(of: currentPath))
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("File Actions")
                }
            }
            .task(id: currentPath) {
                await reloadGuestDirectory()
            }
            .onChange(of: linuxManager.isRunning) { _, isRunning in
                if isRunning {
                    Task { await reloadGuestDirectory() }
                } else {
                    entries = []
                    loadError = nil
                }
            }
            .alert("New File", isPresented: $showNewFileAlert) {
                TextField("filename.sh", text: $newFileName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Create") { createNewFile() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Create an empty file in \(currentPath).")
            }
            .alert("New Folder", isPresented: $showNewFolderAlert) {
                TextField("folder-name", text: $newFolderName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Create") { createNewFolder() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Create a new directory in \(currentPath).")
            }
            .alert("Rename Item", item: $pendingRenameEntry) { entry in
                TextField("New name", text: $renameText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Rename") { performRename(entry) }
                Button("Cancel", role: .cancel) {}
            } message: { entry in
                Text("Rename \"\(entry.name)\".")
            }
            .alert("Delete Item?", item: $pendingDeleteEntry) { entry in
                Button("Delete \"\(entry.name)\"", role: .destructive) { performDelete(entry) }
                Button("Cancel", role: .cancel) {}
            } message: { entry in
                Text("This permanently removes \(entry.path) from the Linux filesystem.")
            }
            .sheet(item: $activeEditorDoc) { doc in
                LCLinuxGuestFileEditorSheet(document: doc) { updatedText in
                    try await saveGuestFile(path: doc.path, text: updatedText)
                }
            }
            .sheet(item: $shareItem, onDismiss: {
                if let dir = activeExportTempDir {
                    activeExportTempDir = nil
                    cleanupExportDirectory(dir)
                }
            }) { item in
                ActivityViewController(activityItems: [item.url])
                    .presentationDetents([.medium, .large])
            }
        }
    }

    @ViewBuilder
    private var stoppedGuestView: some View {
        switch linuxManager.runtimeState {
        case .booting(let message):
            ContentUnavailableView {
                Label("Booting Linux OS", systemImage: "bolt.horizontal.circle")
            } description: {
                Text(message.isEmpty ? "Starting virtualized Linux environment…" : message)
            } actions: {
                ProgressView()
            }
        case .provisioning(let message, _):
            ContentUnavailableView {
                Label("Installing Linux OS", systemImage: "arrow.down.circle")
            } description: {
                Text(message.isEmpty ? "Setting up Linux root filesystem…" : message)
            } actions: {
                ProgressView()
            }
        case .stopping:
            ContentUnavailableView {
                Label("Stopping Linux OS", systemImage: "power.circle")
            } description: {
                Text("Shutting down the guest filesystem…")
            } actions: {
                ProgressView()
            }
        default:
            ContentUnavailableView {
                Label("Linux OS is Stopped", systemImage: "folder.badge.gearshape")
            } description: {
                Text("Start your Linux OS to browse and edit guest files, or switch to Shared Folders above.")
            } actions: {
                if let target = selectedOrFirstContainer {
                    Button {
                        Task {
                            do {
                                try await linuxManager.startOS(containerId: target.id)
                                await reloadGuestDirectory()
                            } catch {
                                actionError = error.localizedDescription
                            }
                        }
                    } label: {
                        Label("Start Linux", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isRuntimeTransitioning)
                }
                Button("Manage Systems", action: onOpenSystems)
                    .buttonStyle(.bordered)
            }
        }
    }

    private var breadcrumbBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 4) {
                HStack(spacing: 4) {
                    ForEach(Array(breadcrumbSegments.enumerated()), id: \.offset) { index, segment in
                        if index > 0 {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        let isCurrent = (segment.path == currentPath)
                        Button {
                            navigateTo(segment.path)
                        } label: {
                            Text(segment.label)
                                .font(.system(.caption, design: .monospaced).weight(isCurrent ? .semibold : .regular))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                        }
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                        .glassEffect(isCurrent ? .regular.tint(.accentColor.opacity(0.18)) : .regular, in: .capsule)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(.bar)
    }

    private func guestEntryRow(_ entry: LCLinuxGuestFileEntry) -> some View {
        Button {
            if entry.isDirectory {
                navigateTo(entry.path)
            } else {
                openGuestFile(entry)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: iconName(for: entry))
                    .font(.body)
                    .foregroundStyle(iconColor(for: entry))
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        if !entry.permissions.isEmpty {
                            Text(entry.permissions)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if !entry.isDirectory {
                            Text(ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        if let modified = entry.modifiedDate {
                            Text(modified.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }

                Spacer()

                if entry.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                pendingDeleteEntry = entry
            } label: {
                Label("Delete", systemImage: "trash")
            }

            Button {
                renameText = entry.name
                pendingRenameEntry = entry
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .tint(.orange)
        }
        .contextMenu {
            if entry.isDirectory {
                Button("Open Folder", systemImage: "folder") {
                    navigateTo(entry.path)
                }
                Button("Open in Terminal", systemImage: "terminal") {
                    onOpenInTerminal(entry.path)
                }
            } else {
                Button("Edit File", systemImage: "square.and.pencil") {
                    openGuestFile(entry)
                }
                Button("Share / Export", systemImage: "square.and.arrow.up") {
                    exportGuestFile(entry)
                }
            }

            Button("Copy Path", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = entry.path
                statusToast = "Copied \(entry.path)"
            }

            Button("Rename", systemImage: "pencil") {
                renameText = entry.name
                pendingRenameEntry = entry
            }

            Divider()

            Button("Delete", systemImage: "trash", role: .destructive) {
                pendingDeleteEntry = entry
            }
        }
    }

    // MARK: - Shared Folders Browser (LCFileExplorerView)

    private var sharedFoldersBrowser: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(LCLinuxSharedFolderTarget.allCases) { target in
                            let isSelected = (target == selectedSharedFolder)
                            Button {
                                selectedSharedFolder = target
                            } label: {
                                Label(target.title, systemImage: target.systemImage)
                                    .font(.caption.weight(isSelected ? .semibold : .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                            }
                            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                            .glassEffect(isSelected ? .regular.tint(.accentColor.opacity(0.2)) : .regular, in: .capsule)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
            }
            .background(.bar)

            LCFileExplorerView(
                root: makeSharedExplorerRoot(for: selectedSharedFolder)
            )
            .id(selectedSharedFolder)
        }
    }

    private func makeSharedExplorerRoot(for target: LCLinuxSharedFolderTarget) -> LCFileExplorerRoot {
        let url = target.url
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        return LCFileExplorerRoot(title: target.title, rootURL: url)
    }

    // MARK: - Guest Filesystem Operations

    private func navigateTo(_ path: String) {
        let normalized = path.isEmpty ? "/" : path
        currentPath = normalized
    }

    private func parentPath(of path: String) -> String {
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        let parent = (trimmed as NSString).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    private func joinedPath(_ base: String, name: String) -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if base == "/" {
            return "/\(clean)"
        }
        return "\(base)/\(clean)"
    }

    private func reloadGuestDirectory() async {
        guard linuxManager.isRunning else {
            isLoading = false
            loadError = nil
            entries = []
            return
        }
        isLoading = true
        loadError = nil
        do {
            let loaded = try await linuxManager.listGuestDirectory(path: currentPath)
            entries = loaded
        } catch {
            loadError = error.localizedDescription
        }
        isLoading = false
    }

    private func openGuestFile(_ entry: LCLinuxGuestFileEntry) {
        Task {
            do {
                let data = try await linuxManager.readGuestFile(path: entry.path, maxBytes: 512_000)
                if let text = String(data: data, encoding: .utf8) {
                    activeEditorDoc = LCLinuxGuestEditorDocument(
                        path: entry.path,
                        name: entry.name,
                        initialText: text
                    )
                } else {
                    actionError = "\"\(entry.name)\" appears to be a binary file. Use Share / Export from the context menu to inspect it externally."
                }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func saveGuestFile(path: String, text: String) async throws {
        let data = Data(text.utf8)
        try await linuxManager.writeGuestFile(path: path, data: data)
        statusToast = "Saved \((path as NSString).lastPathComponent)"
        await reloadGuestDirectory()
    }

    private func createNewFile() {
        let name = newFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else { return }
        let targetPath = joinedPath(currentPath, name: name)
        Task {
            do {
                try await linuxManager.writeGuestFile(path: targetPath, data: Data())
                await reloadGuestDirectory()
                activeEditorDoc = LCLinuxGuestEditorDocument(path: targetPath, name: name, initialText: "")
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func createNewFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !name.contains("/") else { return }
        let targetPath = joinedPath(currentPath, name: name)
        Task {
            do {
                try await linuxManager.createGuestDirectory(path: targetPath)
                statusToast = "Created \(name)"
                await reloadGuestDirectory()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func performRename(_ entry: LCLinuxGuestFileEntry) {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != entry.name, !trimmed.contains("/") else { return }
        let destination = joinedPath(parentPath(of: entry.path), name: trimmed)
        Task {
            do {
                try await linuxManager.renameGuestPath(from: entry.path, to: destination)
                statusToast = "Renamed to \(trimmed)"
                await reloadGuestDirectory()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func performDelete(_ entry: LCLinuxGuestFileEntry) {
        Task {
            do {
                try await linuxManager.deleteGuestPath(path: entry.path)
                statusToast = "Deleted \(entry.name)"
                await reloadGuestDirectory()
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func exportGuestFile(_ entry: LCLinuxGuestFileEntry) {
        Task {
            do {
                let data = try await linuxManager.readGuestFile(path: entry.path, maxBytes: 16 * 1024 * 1024)
                let safeName = (entry.name as NSString).lastPathComponent
                let fileName = safeName.isEmpty ? "exported-file" : safeName
                let (tempDir, tempURL) = try await Task.detached(priority: .userInitiated) { () throws -> (URL, URL) in
                    let dir = FileManager.default.temporaryDirectory
                        .appendingPathComponent("linux-export-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let fileURL = dir.appendingPathComponent(fileName)
                    try data.write(to: fileURL, options: .atomic)
                    return (dir, fileURL)
                }.value

                if let previousDir = activeExportTempDir {
                    cleanupExportDirectory(previousDir)
                }
                activeExportTempDir = tempDir
                shareItem = LCLinuxExportedFileItem(url: tempURL, tempDirectory: tempDir)
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func cleanupExportDirectory(_ dir: URL) {
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    private func iconName(for entry: LCLinuxGuestFileEntry) -> String {
        if entry.isDirectory { return "folder.fill" }
        if entry.isSymlink { return "link" }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        switch ext {
        case "sh", "bash", "zsh": return "terminal.fill"
        case "swift", "c", "h", "cpp", "rs", "py", "js", "ts", "go": return "chevron.left.forwardslash.chevron.right"
        case "json", "yaml", "yml", "toml", "conf", "cfg", "ini": return "curlybraces"
        case "md", "txt", "log": return "doc.text.fill"
        case "tar", "gz", "xz", "zip", "tgz": return "doc.zipper"
        default: return "doc.fill"
        }
    }

    private func iconColor(for entry: LCLinuxGuestFileEntry) -> Color {
        if entry.isDirectory { return .accentColor }
        if entry.isSymlink { return .purple }
        return .secondary
    }
}

// MARK: - Inline Guest File Editor Sheet

private struct LCLinuxGuestFileEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let document: LCLinuxGuestEditorDocument
    let onSave: (String) async throws -> Void

    @State private var text: String
    @State private var jumpToLine: Int? = nil
    @State private var isSaving = false
    @State private var hasUnsavedChanges = false
    @State private var errorMessage: String?

    init(
        document: LCLinuxGuestEditorDocument,
        onSave: @escaping (String) async throws -> Void
    ) {
        self.document = document
        self.onSave = onSave
        _text = State(initialValue: document.initialText)
    }

    var body: some View {
        NavigationStack {
            LCStudioCodeEditorView(
                text: $text,
                filePath: document.path,
                diagnostics: [],
                jumpToLine: $jumpToLine,
                isEditable: !isSaving,
                readOnlyLabel: "Saving…",
                onSaveShortcut: { saveFile() }
            )
            .navigationTitle(document.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        saveFile()
                    } label: {
                        if isSaving {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Save")
                        }
                    }
                    .disabled(isSaving || !hasUnsavedChanges)
                    .keyboardShortcut("s", modifiers: .command)
                }
            }
            .onChange(of: text) { _, newValue in
                hasUnsavedChanges = (newValue != document.initialText)
            }
            .alert("Save Failed", item: $errorMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0) }
        }
    }

    private func saveFile() {
        guard !isSaving else { return }
        isSaving = true
        Task {
            do {
                try await onSave(text)
                hasUnsavedChanges = false
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
            isSaving = false
        }
    }
}
