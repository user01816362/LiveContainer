//
//  LCBuilderFileTreeDrawer.swift
//  LiveContainerSwiftUI
//
//  Sheet drawer showing the project's nested folder hierarchy with live search,
//  new file/folder creation, rename, and delete actions.
//

import SwiftUI

private struct LCBuilderFileNode: Identifiable, Hashable {
    var id: String { relativePath }
    let name: String
    let relativePath: String
    let isFolder: Bool
    var children: [LCBuilderFileNode]?
}

private struct LCBuilderFolderTarget: Identifiable {
    var id: String { prefix }
    let prefix: String
}

struct LCBuilderFileTreeDrawer: View {
    @Environment(\.dismiss) private var dismiss

    let projectId: String
    let projectName: String
    let activeFilePath: String?
    let dirtyFiles: Set<String>
    let diagnosticSeverityByFile: [String: LCStudioDiagnosticSeverity]
    let onSelectFile: (String) -> Void
    let onFilesMutated: (String?) -> Void

    @State private var rootNodes: [LCBuilderFileNode] = []
    @State private var allFiles: [String] = []
    @State private var searchText = ""
    @State private var newFileTarget: LCBuilderFolderTarget?
    @State private var showNewFolderAlert = false
    @State private var newFolderPath = "Sources/NewFolder"
    @State private var renamingPath: String?
    @State private var renameDestinationPath = ""
    @State private var pendingDeletePath: String?
    @State private var errorMessage: String?

    private var trimmedSearch: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var filteredFlatFiles: [String] {
        trimmedSearch.isEmpty ? allFiles : allFiles.filter { $0.localizedCaseInsensitiveContains(trimmedSearch) }
    }

    var body: some View {
        NavigationStack {
            List {
                if trimmedSearch.isEmpty {
                    if rootNodes.isEmpty {
                        ContentUnavailableView("No Files", systemImage: "doc.text", description: Text("Tap + to add a file or folder."))
                    } else {
                        OutlineGroup(rootNodes, children: \.children) { node in nodeRow(node) }
                    }
                } else if filteredFlatFiles.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                } else {
                    ForEach(filteredFlatFiles, id: \.self) { path in
                        fileRow(
                            name: (path as NSString).lastPathComponent,
                            relativePath: path,
                            subtitle: (path as NSString).deletingLastPathComponent
                        )
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $searchText, prompt: "Search files")
            .navigationTitle(projectName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { newFileTarget = LCBuilderFolderTarget(prefix: "Sources") } label: {
                            Label("New File…", systemImage: "doc.badge.plus")
                        }
                        Button {
                            newFolderPath = "Sources/NewFolder"
                            showNewFolderAlert = true
                        } label: { Label("New Folder…", systemImage: "folder.badge.plus") }
                    } label: { Label("Add", systemImage: "plus") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
            .sheet(item: $newFileTarget) { target in
                LCBuilderNewFileSheet(projectId: projectId, initialFolderPrefix: target.prefix) { created in
                    reloadTree(); onFilesMutated(created); onSelectFile(created); dismiss()
                }
            }
            .alert("New Folder", isPresented: $showNewFolderAlert) {
                TextField("Sources/Subfolder", text: $newFolderPath).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Create") { createFolder() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Enter a project-relative folder path.") }
            .alert("Rename File", item: $renamingPath) { sourcePath in
                TextField("Relative Path", text: $renameDestinationPath).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button("Rename") { performRename(from: sourcePath) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Move or rename `\($0)` within the project.") }
            .alert("Delete File?", item: $pendingDeletePath) { targetPath in
                Button("Delete", role: .destructive) { performDelete(targetPath) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Permanently remove `\($0)` from \(projectName)?") }
            .alert("File Tree", item: $errorMessage) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
            .onAppear { reloadTree() }
        }
    }

    @ViewBuilder
    private func nodeRow(_ node: LCBuilderFileNode) -> some View {
        if node.isFolder {
            Label(node.name, systemImage: "folder.fill")
                .foregroundStyle(.primary)
                .contextMenu {
                    Button { newFileTarget = LCBuilderFolderTarget(prefix: node.relativePath) } label: {
                        Label("New File in Folder…", systemImage: "doc.badge.plus")
                    }
                    Button {
                        newFolderPath = "\(node.relativePath)/NewFolder"
                        showNewFolderAlert = true
                    } label: { Label("New Subfolder…", systemImage: "folder.badge.plus") }
                }
        } else {
            fileRow(name: node.name, relativePath: node.relativePath, subtitle: nil)
        }
    }

    private func fileRow(name: String, relativePath: String, subtitle: String?) -> some View {
        let isActive = relativePath == activeFilePath
        let isProtected = relativePath.lowercased() == "project.json"
        let severity = diagnosticSeverityByFile[relativePath]

        return Button {
            onSelectFile(relativePath); dismiss()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: relativePath.hasSuffix(".swift") ? "swift" : "doc.text")
                    .font(.subheadline).foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                    .frame(width: 20).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).font(.subheadline.weight(isActive ? .semibold : .regular))
                        .foregroundStyle(isActive ? Color.accentColor : .primary).lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                if dirtyFiles.contains(relativePath) { Circle().fill(Color.accentColor).frame(width: 6, height: 6) }
                if let severity, severity != .note {
                    Circle().fill(severity == .error ? Color.red : Color.orange).frame(width: 7, height: 7)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isProtected {
                Button(role: .destructive) { pendingDeletePath = relativePath } label: { Label("Delete", systemImage: "trash") }
            }
        }
        .contextMenu {
            Button { onSelectFile(relativePath); dismiss() } label: { Label("Open", systemImage: "doc.text") }
            if !isProtected {
                Button { renameDestinationPath = relativePath; renamingPath = relativePath } label: { Label("Rename…", systemImage: "pencil") }
                Button(role: .destructive) { pendingDeletePath = relativePath } label: { Label("Delete", systemImage: "trash") }
            }
        }
    }

    private func reloadTree() {
        allFiles = LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        rootNodes = Self.scanDirectory(at: LCStudioProjectStore.projectDirectory(id: projectId), relativePrefix: "")
    }

    private func createFolder() {
        let cleaned = newFolderPath.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty else { return }
        do {
            let folderURL = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: cleaned)
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            reloadTree()
        } catch { errorMessage = error.localizedDescription }
    }

    private func performRename(from sourcePath: String) {
        let dest = renameDestinationPath.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !dest.isEmpty, dest != sourcePath else { return }
        let lower = dest.lowercased()
        guard lower != "project.json" && lower != "build-settings.json" && !lower.hasPrefix(".build") else {
            errorMessage = "Cannot rename into a protected path."; return
        }
        do {
            try LCBuilderWorkspaceIO.renameFile(projectId: projectId, from: sourcePath, to: dest)
            reloadTree(); onFilesMutated(dest)
        } catch { errorMessage = error.localizedDescription }
    }

    private func performDelete(_ path: String) {
        do {
            try LCBuilderWorkspaceIO.deleteFile(projectId: projectId, relativePath: path)
            reloadTree(); onFilesMutated(nil)
        } catch { errorMessage = error.localizedDescription }
    }

    private static let skippedNames: Set<String> = [
        ".build", ".git", ".DS_Store", "build-settings.json",
        ".venv", "node_modules", ".next", "__pycache__", ".vite", "dist"
    ]

    private static func scanDirectory(at url: URL, relativePrefix: String) -> [LCBuilderFileNode] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: []
        ) else { return [] }

        return entries.compactMap { entry -> LCBuilderFileNode? in
            let name = entry.lastPathComponent
            guard !skippedNames.contains(name),
                  let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  vals.isSymbolicLink != true else { return nil }
            let rel = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
            if vals.isDirectory == true {
                return LCBuilderFileNode(name: name, relativePath: rel, isFolder: true, children: scanDirectory(at: entry, relativePrefix: rel))
            }
            return LCBuilderFileNode(name: name, relativePath: rel, isFolder: false, children: nil)
        }
        .sorted { $0.isFolder != $1.isFolder ? $0.isFolder : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
