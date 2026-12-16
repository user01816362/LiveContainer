//
//  LCStudioHubView.swift
//  LiveContainerSwiftUI
//
//  Unified Liquid Glass Studio Hub switching between the AI Agent, on-device
//  Studio IDE project workspace, and Organized Binary Dump Library.
//

import SwiftUI

struct LCStudioHubView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sharedModel: SharedModel
    private let manager = LCAgentSessionManager.shared

    @State private var requestedIDEFilePath: String?

    var body: some View {
        NavigationStack {
            Group {
                switch sharedModel.activeStudioSection {
                case .agent:
                    LCAgentChatView { filePath in
                        requestedIDEFilePath = filePath
                        sharedModel.activeStudioSection = .ide
                    }
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)
                case .ide:
                    LCStudioIDEWorkspaceView(
                        requestedFilePath: $requestedIDEFilePath,
                        onAskAgentAboutFile: { relativePath in
                            let projectName = manager.projects.first(where: { $0.id == manager.activeProjectId })?.name ?? "active project"
                            sharedModel.studioInitialPrompt = "Inspect `\(relativePath)` in \(projectName) and help me review or improve it."
                            sharedModel.activeStudioSection = .agent
                        }
                    )
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)
                case .dumps:
                    LCDumpLibraryView(showsDoneButton: false)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel("Close Studio")
                }

                ToolbarItem(placement: .principal) {
                    Picker("Studio Section", selection: $sharedModel.activeStudioSection) {
                        ForEach(LCStudioSection.allCases) { section in
                            Text(section.displayName)
                                .tag(section)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 240)
                    .accessibilityLabel("Studio Section")
                }
            }
        }
        .onAppear {
            manager.reloadAll()
        }
    }
}

// MARK: - Studio IDE Workspace (Milestone 3 Foundation)

private struct LCStudioIDEFileRoute: Hashable, Identifiable {
    let projectId: String
    let relativePath: String

    var id: String { "\(projectId)::\(relativePath)" }
}

private struct LCStudioIDEWorkspaceView: View {
    @Binding var requestedFilePath: String?
    let onAskAgentAboutFile: (String) -> Void

    private let manager = LCAgentSessionManager.shared

    @State private var relativeFiles: [String] = []
    @State private var searchText = ""
    @State private var filteredFiles: [String] = []
    @State private var showNewProjectSheet = false
    @State private var showNewFileSheet = false
    @State private var pendingDeleteProject: LCStudioProjectInfo?
    @State private var openFileRoute: LCStudioIDEFileRoute?
    @State private var errorMessage: String?

    private var activeProject: LCStudioProjectInfo? {
        if let activeId = manager.activeProjectId,
           let match = manager.projects.first(where: { $0.id == activeId }) {
            return match
        }
        return manager.projects.first
    }

    var body: some View {
        VStack(spacing: 0) {
            LCStudioIDEProjectBar(
                projects: manager.projects,
                activeProject: activeProject,
                onSelectProject: { projectId in
                    manager.selectProject(id: projectId)
                    reloadFiles()
                },
                onCreateProject: { showNewProjectSheet = true },
                onCreateFile: { showNewFileSheet = true },
                onRefresh: {
                    manager.reloadAll()
                    reloadFiles()
                },
                onRequestDeleteProject: { project in
                    pendingDeleteProject = project
                }
            )

            if let project = activeProject {
                List {
                    Section {
                        LCStudioIDEProjectMetadataCard(project: project, fileCount: relativeFiles.count)
                            .listRowInsets(EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14))
                            .listRowBackground(Color.clear)
                    }

                    Section {
                        if filteredFiles.isEmpty {
                            if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                ContentUnavailableView.search(text: searchText)
                                    .listRowBackground(Color.clear)
                            } else {
                                ContentUnavailableView(
                                    "No Project Files",
                                    systemImage: "doc.text",
                                    description: Text("Add a new Swift source file or ask the AI Agent to scaffold code into this project.")
                                )
                                .listRowBackground(Color.clear)
                            }
                        } else {
                            ForEach(filteredFiles, id: \.self) { relativePath in
                                NavigationLink {
                                    LCStudioIDEFileEditorView(
                                        projectId: project.id,
                                        relativePath: relativePath,
                                        onAskAgent: {
                                            onAskAgentAboutFile(relativePath)
                                        }
                                    )
                                } label: {
                                    LCStudioIDEFileRow(relativePath: relativePath)
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text("Files (\(filteredFiles.count))")
                            Spacer()
                            Button {
                                showNewFileSheet = true
                            } label: {
                                Label("New File", systemImage: "doc.badge.plus")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .searchable(text: $searchText, prompt: "Filter project files")
                .refreshable {
                    manager.reloadAll()
                    reloadFiles()
                }
            } else {
                LCStudioIDEEmptyProjectsView {
                    showNewProjectSheet = true
                }
            }
        }
        .navigationDestination(item: $openFileRoute) { route in
            LCStudioIDEFileEditorView(
                projectId: route.projectId,
                relativePath: route.relativePath,
                onAskAgent: {
                    onAskAgentAboutFile(route.relativePath)
                }
            )
        }
        .sheet(isPresented: $showNewProjectSheet) {
            LCStudioNewProjectSheet { name, template in
                createProject(name: name, template: template)
            }
        }
        .sheet(isPresented: $showNewFileSheet) {
            if let project = activeProject {
                LCStudioNewFileSheet(projectId: project.id) { createdRelativePath in
                    reloadFiles()
                    openFileRoute = LCStudioIDEFileRoute(
                        projectId: project.id,
                        relativePath: createdRelativePath
                    )
                }
            }
        }
        .confirmationDialog(
            "Delete Studio Project?",
            item: $pendingDeleteProject,
            titleVisibility: .visible
        ) { project in
            Button("Delete \"\(project.name)\"", role: .destructive) {
                deleteProject(project)
            }
            Button("Cancel", role: .cancel) {}
        } message: { project in
            Text("This permanently deletes \"\(project.name)\" and all source files inside its StudioProjects folder.")
        }
        .alert("Studio IDE Error", item: $errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .onAppear {
            syncActiveProjectAndFiles()
            openRequestedFileIfNeeded()
        }
        .onChange(of: manager.activeProjectId) { _, _ in
            reloadFiles()
        }
        .onChange(of: manager.projects) { _, _ in
            reloadFiles()
        }
        .onChange(of: searchText) { _, _ in
            rebuildFilteredFiles()
        }
        .onChange(of: requestedFilePath) { _, _ in
            openRequestedFileIfNeeded()
        }
    }

    private func syncActiveProjectAndFiles() {
        if manager.activeProjectId == nil, let first = manager.projects.first {
            manager.selectProject(id: first.id)
        }
        reloadFiles()
    }

    private func reloadFiles() {
        guard let projectId = activeProject?.id else {
            relativeFiles = []
            filteredFiles = []
            return
        }
        relativeFiles = LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        rebuildFilteredFiles()
    }

    private func rebuildFilteredFiles() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            filteredFiles = relativeFiles
        } else {
            filteredFiles = relativeFiles.filter { $0.localizedCaseInsensitiveContains(query) }
        }
    }

    private func openRequestedFileIfNeeded() {
        guard let path = requestedFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty,
              let project = activeProject else {
            return
        }
        requestedFilePath = nil
        let normalized = path.hasPrefix("/") ? String(path.dropFirst()) : path
        openFileRoute = LCStudioIDEFileRoute(projectId: project.id, relativePath: normalized)
    }

    private func createProject(name: String, template: String) {
        do {
            _ = try manager.createProject(name: name, template: template)
            reloadFiles()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func deleteProject(_ project: LCStudioProjectInfo) {
        do {
            try manager.deleteProject(id: project.id)
            reloadFiles()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - IDE Project Bar & Metadata Card

private struct LCStudioIDEProjectBar: View {
    let projects: [LCStudioProjectInfo]
    let activeProject: LCStudioProjectInfo?
    let onSelectProject: (String) -> Void
    let onCreateProject: () -> Void
    let onCreateFile: () -> Void
    let onRefresh: () -> Void
    let onRequestDeleteProject: (LCStudioProjectInfo) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Menu {
                if !projects.isEmpty {
                    Section("Projects") {
                        ForEach(projects) { project in
                            Button {
                                onSelectProject(project.id)
                            } label: {
                                if project.id == activeProject?.id {
                                    Label(project.name, systemImage: "checkmark")
                                } else {
                                    Text(project.name)
                                }
                            }
                        }
                    }
                    Divider()
                }

                Button("New Project…", systemImage: "folder.badge.plus", action: onCreateProject)

                if let activeProject {
                    Button("Delete \"\(activeProject.name)\"…", systemImage: "trash", role: .destructive) {
                        onRequestDeleteProject(activeProject)
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text(activeProject?.name ?? "Select Project")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .accessibilityLabel("Active Studio Project: \(activeProject?.name ?? "None")")

            Spacer(minLength: 4)

            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 4) {
                    if activeProject != nil {
                        Button(action: onCreateFile) {
                            Image(systemName: "doc.badge.plus")
                                .font(.subheadline)
                                .frame(width: 30, height: 30)
                        }
                        .accessibilityLabel("New Source File")
                    }

                    Button(action: onCreateProject) {
                        Image(systemName: "folder.badge.plus")
                            .font(.subheadline)
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Create New Project")

                    Button(action: onRefresh) {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline)
                            .frame(width: 30, height: 30)
                    }
                    .accessibilityLabel("Refresh Project Files")
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .glassEffect(.regular, in: .capsule)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct LCStudioIDEProjectMetadataCard: View {
    let project: LCStudioProjectInfo
    let fileCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(project.name)
                    .font(.headline)
                Spacer()
                LCAgentBadgePill("SDK \(project.sdkVersion)", systemImage: "swift", tint: .orange)
            }

            Text(project.bundleIdentifier)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 10) {
                Label("\(fileCount) files", systemImage: "doc.on.doc")
                Label("iOS \(project.minimumIOSVersion)+", systemImage: "iphone")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }
}

private struct LCStudioIDEFileRow: View {
    let relativePath: String

    var body: some View {
        let icon = fileIcon(for: relativePath)
        let tint = fileTint(for: relativePath)
        let fileName = LCAgentDisplayHelpers.fileDisplayName(for: relativePath)
        let parentDir = relativePath.contains("/")
            ? String(relativePath.prefix(upTo: relativePath.lastIndex(of: "/")!))
            : ""

        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.body)
                .foregroundStyle(tint)
                .frame(width: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(fileName)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if !parentDir.isEmpty {
                    Text(parentDir)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private func fileIcon(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "h", "m", "mm", "c", "cpp": return "chevron.left.forwardslash.chevron.right"
        case "json", "plist", "xml", "yaml", "yml": return "curlybraces"
        case "md", "txt": return "doc.text"
        default: return "doc"
        }
    }

    private func fileTint(for path: String) -> Color {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return .orange
        case "h", "m", "mm", "c", "cpp": return .blue
        case "json", "plist": return .purple
        case "md": return .teal
        default: return .secondary
        }
    }
}

private struct LCStudioIDEEmptyProjectsView: View {
    let onCreateProject: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            ContentUnavailableView {
                Label("No Studio Projects", systemImage: "hammer.fill")
            } description: {
                Text("Create an on-device Swift project to browse and edit code directly or build collaboratively with the AI Agent.")
            } actions: {
                Button(action: onCreateProject) {
                    Label("Create Studio Project", systemImage: "folder.badge.plus")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.glassProminent)
            }
            Spacer()
        }
        .padding()
    }
}

// MARK: - Quick File Viewer & Editor

private struct LCStudioIDEFileEditorView: View {
    let projectId: String
    let relativePath: String
    let onAskAgent: () -> Void

    @State private var content = ""
    @State private var savedContent = ""
    @State private var isLoaded = false
    @State private var saveToast: String?
    @State private var errorMessage: String?

    private var isDirty: Bool {
        isLoaded && content != savedContent
    }

    private var lineCount: Int {
        content.isEmpty ? 0 : content.split(separator: "\n", omittingEmptySubsequences: false).count
    }

    var body: some View {
        VStack(spacing: 0) {
            TextEditor(text: $content)
                .font(.callout.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10)
                .padding(.top, 6)

            HStack(spacing: 10) {
                Text(relativePath)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                if isDirty {
                    LCAgentBadgePill("Unsaved", tint: .orange)
                }
                Text("\(lineCount) lines")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: .rect(cornerRadius: 0))
        }
        .navigationTitle(LCAgentDisplayHelpers.fileDisplayName(for: relativePath))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button(action: onAskAgent) {
                    Image(systemName: "sparkles")
                }
                .accessibilityLabel("Ask AI Agent about this file")

                if isDirty {
                    Button("Revert") {
                        content = savedContent
                    }
                }

                Button("Save") {
                    saveFile()
                }
                .fontWeight(.semibold)
                .disabled(!isDirty)
            }
        }
        .overlay(alignment: .bottom) {
            if let saveToast {
                Text(saveToast)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.bottom, 48)
                    .transition(.opacity)
            }
        }
        .alert("File Error", item: $errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .onAppear {
            loadFile()
        }
        .task(id: saveToast) {
            guard saveToast != nil else { return }
            try? await Task.sleep(for: .seconds(1.8))
            saveToast = nil
        }
    }

    private func resolvedFileURL() throws -> URL {
        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let candidate = projectDir
            .appendingPathComponent(relativePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let rootPrefix = projectDir.path.hasSuffix("/") ? projectDir.path : projectDir.path + "/"
        guard candidate.path.hasPrefix(rootPrefix) else {
            throw NSError(
                domain: "LCStudioIDE",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Refused to access path outside project directory."]
            )
        }
        return candidate
    }

    private func loadFile() {
        do {
            let url = try resolvedFileURL()
            let loaded = try String(contentsOf: url, encoding: .utf8)
            content = loaded
            savedContent = loaded
            isLoaded = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveFile() {
        do {
            let url = try resolvedFileURL()
            try content.write(to: url, atomically: true, encoding: .utf8)
            savedContent = content
            saveToast = "Saved \(LCAgentDisplayHelpers.fileDisplayName(for: relativePath))"
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

// MARK: - New Project & New File Sheets

private struct LCStudioNewProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onCreate: (String, String) -> Void

    @State private var projectName = ""
    @State private var selectedTemplate = "swiftui"

    private static let templates: [(id: String, name: String, description: String)] = [
        ("swiftui", "SwiftUI App", "Modern SwiftUI entry point with Liquid Glass view scaffold."),
        ("uikit", "UIKit App", "Classic UIKit AppDelegate / SceneDelegate project layout."),
        ("tweak", "Dylib / Tweak", "Lightweight Swift/ObjC tweak & hook source template.")
    ]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Project Name (e.g. GlassCounter)", text: $projectName)
                        .autocorrectionDisabled()
                } header: {
                    Text("Name")
                }

                Section {
                    ForEach(Self.templates, id: \.id) { item in
                        Button {
                            selectedTemplate = item.id
                        } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(item.description)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 6)
                                if selectedTemplate == item.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(.tint)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("Template")
                }
            }
            .navigationTitle("New Studio Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Create") {
                        let trimmed = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        onCreate(trimmed, selectedTemplate)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct LCStudioNewFileSheet: View {
    @Environment(\.dismiss) private var dismiss
    let projectId: String
    let onCreated: (String) -> Void

    @State private var relativePath = "Sources/NewView.swift"
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Sources/MyFile.swift", text: $relativePath)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                } header: {
                    Text("Relative File Path")
                } footer: {
                    Text("Intermediate folders are created automatically inside the project workspace.")
                }
            }
            .navigationTitle("New File")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Create") {
                        createFile()
                    }
                    .fontWeight(.semibold)
                    .disabled(relativePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("Cannot Create File", item: $errorMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
        }
    }

    private func createFile() {
        let cleaned = relativePath
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleaned.isEmpty, !cleaned.contains("..") else {
            errorMessage = "Enter a valid relative path without '..'."
            return
        }

        let projectDir = LCStudioProjectStore.projectDirectory(id: projectId)
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let destination = projectDir
            .appendingPathComponent(cleaned)
            .standardizedFileURL
        let rootPrefix = projectDir.path.hasSuffix("/") ? projectDir.path : projectDir.path + "/"
        guard destination.path.hasPrefix(rootPrefix) else {
            errorMessage = "Path must stay inside the active Studio project."
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let starterContent: String
            if destination.pathExtension.lowercased() == "swift" {
                starterContent = """
                //
                //  \(destination.lastPathComponent)
                //

                import SwiftUI

                """
            } else {
                starterContent = ""
            }
            try starterContent.write(to: destination, atomically: true, encoding: .utf8)
            onCreated(cleaned)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
