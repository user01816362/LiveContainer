//
//  LCBuilderProjectsTab.swift
//  LiveContainerSwiftUI
//
//  Appwright-style Projects list tab in LiveContainer Builder with search,
//  Agent creation shortcut, ZIP/GitHub import, duplicate/rename/delete, and
//  artifact/ZIP export.
//

import SwiftUI
import UniformTypeIdentifiers

private enum LCBuilderProjectsSheet: Identifiable {
    case newProject, importGitHub, share(URL)

    var id: String {
        switch self {
        case .newProject: return "newProject"
        case .importGitHub: return "importGitHub"
        case .share(let url): return "share::\(url.path)"
        }
    }
}

struct LCBuilderProjectsTab: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Binding var selectedProjectId: String?
    let onOpenProjectInEditor: (String) -> Void
    let onDismissBuilder: () -> Void

    private let agentManager = LCAgentSessionManager.shared
    private let buildManager = LCStudioBuildManager.shared

    @State private var projects: [LCStudioProjectInfo] = []
    @State private var searchText = ""
    @State private var activeSheet: LCBuilderProjectsSheet?
    @State private var showImportZipPicker = false
    @State private var pendingDeleteProject: LCStudioProjectInfo?
    @State private var renamingProject: LCStudioProjectInfo?
    @State private var renameName = ""
    @State private var renameBundleID = ""
    @State private var statusToast: String?
    @State private var errorMessage: String?

    private var filteredProjects: [LCStudioProjectInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return projects }
        return projects.filter {
            $0.name.localizedCaseInsensitiveContains(query) || $0.bundleIdentifier.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !filteredProjects.isEmpty {
                    Section {
                        ForEach(filteredProjects) { project in projectRow(for: project) }
                    } footer: {
                        Text("\(projects.count) project\(projects.count == 1 ? "" : "s") in StudioProjects")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay { emptyStateOverlay }
            .overlay(alignment: .bottom) {
                if let statusToast {
                    Text(statusToast)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.bottom, 12)
                        .transition(.opacity)
                }
            }
            .searchable(text: $searchText, prompt: "Search projects")
            .navigationTitle("Projects")
            .toolbar { toolbarContent }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .newProject:
                    LCBuilderNewProjectSheet { created in
                        refreshProjects(); agentManager.reloadAll(); onOpenProjectInEditor(created.id)
                    }
                case .importGitHub:
                    LCBuilderGitHubImportSheet { imported in
                        refreshProjects(); agentManager.reloadAll()
                        statusToast = "Imported \(imported.name)"; onOpenProjectInEditor(imported.id)
                    }
                case .share(let url):
                    ActivityViewController(activityItems: [url]).presentationDetents([.medium, .large])
                }
            }
            .fileImporter(isPresented: $showImportZipPicker, allowedContentTypes: [.zip, .archive]) { handleImportZip($0) }
            .alert("Rename Project", item: $renamingProject) { project in
                TextField("Project Name", text: $renameName)
                TextField("Bundle Identifier", text: $renameBundleID)
                Button("Save") { performRename(project) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in Text("Update the project display name and bundle identifier.") }
            .alert("Delete Project?", item: $pendingDeleteProject) { project in
                Button("Delete \"\(project.name)\"", role: .destructive) { performDelete(project) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("This permanently deletes \"\($0.name)\" and all source files in StudioProjects.") }
            .alert("Projects", item: $errorMessage) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
            .onAppear { refreshProjects() }
            .onChange(of: agentManager.projects) { _, _ in refreshProjects() }
            .onChange(of: buildManager.buildHistory.first) { _, _ in refreshProjects() }
            .task(id: statusToast) {
                guard statusToast != nil else { return }
                try? await Task.sleep(for: .seconds(2.2))
                guard !Task.isCancelled else { return }
                statusToast = nil
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button(action: onDismissBuilder) { Image(systemName: "xmark") }.accessibilityLabel("Close Builder")
        }

        ToolbarItemGroup(placement: .topBarTrailing) {
            Button {
                sharedModel.openAgent(
                    prompt: "Create a new iOS project in LiveContainer Builder. Ask me what I want to build and scaffold the files.",
                    floating: true
                )
            } label: { Label("New with Agent", systemImage: "sparkles") }

            Menu {
                Button { activeSheet = .newProject } label: { Label("New Project…", systemImage: "folder.badge.plus") }
                Button { showImportZipPicker = true } label: { Label("Import ZIP…", systemImage: "doc.zipper") }
                Button { activeSheet = .importGitHub } label: { Label("Import from GitHub…", systemImage: "arrow.down.circle") }
            } label: { Label("Add Project", systemImage: "plus") }
        }
    }

    @ViewBuilder
    private var emptyStateOverlay: some View {
        if projects.isEmpty {
            ContentUnavailableView {
                Label("No Projects Yet", systemImage: "hammer.fill")
            } description: {
                Text("Create an iOS app, LiveContainer module (.dylib), or dynamic framework — or import a ZIP or GitHub repo.")
            } actions: {
                Button { activeSheet = .newProject } label: { Label("New Project", systemImage: "folder.badge.plus") }
                    .buttonStyle(.glassProminent)
                Button {
                    sharedModel.openAgent(prompt: "Create a new iOS project in LiveContainer Builder. Ask me what I want to build.", floating: true)
                } label: { Label("New with Agent", systemImage: "sparkles") }
                .buttonStyle(.glass)
            }
        } else if filteredProjects.isEmpty {
            ContentUnavailableView.search(text: searchText)
        }
    }

    private func projectRow(for project: LCStudioProjectInfo) -> some View {
        let targetType = buildManager.loadSettings(for: project.id).targetType
        let actionTitle = LCBuilderTargetPresentation.buildActionTitle(for: targetType)
        let actionIcon = LCBuilderTargetPresentation.buildActionIcon(for: targetType)

        return Button { onOpenProjectInEditor(project.id) } label: {
            LCBuilderProjectRow(
                project: project,
                targetType: targetType,
                languageBadge: LCBuilderTargetPresentation.badgeLabel(for: project.id, targetType: targetType),
                lastBuild: buildManager.lastBuildByProject[project.id],
                isBuilding: buildManager.isBuilding && selectedProjectId == project.id,
                isSelected: selectedProjectId == project.id
            )
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button { triggerQuickBuild(project: project, targetType: targetType) } label: { Label(actionTitle, systemImage: actionIcon) }
                .tint(.accentColor).disabled(buildManager.isBuilding)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) { pendingDeleteProject = project } label: { Label("Delete", systemImage: "trash") }
                .disabled(buildManager.isBuilding)
        }
        .contextMenu {
            LCBuilderProjectContextActions(
                targetType: targetType,
                isBuilding: buildManager.isBuilding,
                onOpen: { onOpenProjectInEditor(project.id) },
                onBuild: { triggerQuickBuild(project: project, targetType: targetType) },
                onDuplicate: { duplicateProject(project) },
                onRename: { renameName = project.name; renameBundleID = project.bundleIdentifier; renamingProject = project },
                onExportZip: { exportZip(projectId: project.id) },
                onExportArtifact: { exportBuiltArtifact(projectId: project.id, targetType: targetType) },
                onDelete: { pendingDeleteProject = project }
            )
        }
    }

    private func refreshProjects() { projects = LCStudioProjectStore.listProjects() }

    private func triggerQuickBuild(project: LCStudioProjectInfo, targetType: LCStudioTargetType) {
        selectedProjectId = project.id
        let mode = LCBuilderTargetPresentation.quickLaunchMode(for: targetType)
        Task {
            let result = await buildManager.performBuild(
                projectId: project.id, launchMode: mode, optimizationOverride: nil,
                clean: false, maxCompileJobsOverride: nil, attachDebug: false, showFloatingOverlay: true
            )
            statusToast = result.succeeded ? "Built \(project.name)" : "Build failed (\(result.errorCount) error(s))"
            refreshProjects()
        }
    }

    private func duplicateProject(_ project: LCStudioProjectInfo) {
        do {
            let cloned = try LCStudioProjectStore.cloneProject(
                id: project.id, newName: "\(project.name) Copy", newBundleIdentifier: "\(project.bundleIdentifier).copy"
            )
            refreshProjects(); agentManager.reloadAll(); statusToast = "Duplicated \(cloned.name)"
        } catch { errorMessage = error.localizedDescription }
    }

    private func performRename(_ project: LCStudioProjectInfo) {
        let name = renameName.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundle = renameBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            _ = try LCStudioProjectStore.updateProjectMetadata(
                id: project.id, name: name, bundleIdentifier: bundle.isEmpty ? project.bundleIdentifier : bundle
            )
            refreshProjects(); agentManager.reloadAll(); statusToast = "Renamed to \(name)"
        } catch { errorMessage = error.localizedDescription }
    }

    private func performDelete(_ project: LCStudioProjectInfo) {
        guard !buildManager.isBuilding else { return }
        do {
            try LCStudioProjectStore.deleteProject(id: project.id)
            if selectedProjectId == project.id { selectedProjectId = LCStudioProjectStore.listProjects().first?.id }
            refreshProjects(); agentManager.reloadAll(); statusToast = "Deleted \(project.name)"
        } catch { errorMessage = error.localizedDescription }
    }

    private func exportZip(projectId: String) {
        Task {
            do { activeSheet = .share(try await buildManager.exportProjectZip(projectId: projectId)) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func exportBuiltArtifact(projectId: String, targetType: LCStudioTargetType) {
        let artifact = LCBuilderTargetPresentation.artifactKind(for: targetType)
        Task {
            do { activeSheet = .share(try await buildManager.exportArtifact(projectId: projectId, artifact: artifact)) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func handleImportZip(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            Task {
                do {
                    let imported = try await buildManager.importProjectZip(from: url)
                    refreshProjects(); agentManager.reloadAll()
                    statusToast = "Imported \(imported.name)"; onOpenProjectInEditor(imported.id)
                } catch { errorMessage = error.localizedDescription }
            }
        case .failure(let error): errorMessage = error.localizedDescription
        }
    }
}
