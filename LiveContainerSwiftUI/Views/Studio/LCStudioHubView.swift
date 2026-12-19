//
//  LCStudioHubView.swift
//  LiveContainerSwiftUI
//
//  Unified Liquid Glass Studio Hub switching between the AI Agent, full
//  on-device Studio IDE workspace (syntax-highlighted editor, multi-file tabs,
//  Multi-SDK & Build Settings, one-tap Build/Run/Debug/Export IPA, collapsible
//  Diagnostics & Build Log tray, GitHub/ZIP project import-export), and
//  Organized Binary Dump Library.
//

import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct LCStudioHubView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sharedModel: SharedModel
    private let manager = LCAgentSessionManager.shared

    @State private var requestedIDEFilePath: String?
    @State private var pendingDumpIdToOpen: String? = nil
    @State private var navigationPath = NavigationPath()
    @State private var lastOpenFileByProject: [String: String] = [:]

    var body: some View {
        NavigationStack(path: $navigationPath) {
            Group {
                switch sharedModel.activeStudioSection {
                case .agent:
                    LCAgentChatView(
                        onOpenFileInIDE: { filePath in
                            requestedIDEFilePath = filePath
                            sharedModel.activeStudioSection = .ide
                        },
                        onOpenDump: { dumpId in
                            pendingDumpIdToOpen = dumpId
                            sharedModel.activeStudioSection = .dumps
                        }
                    )
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)
                case .ide:
                    LCStudioIDEWorkspaceView(
                        requestedFilePath: $requestedIDEFilePath,
                        lastOpenFileByProject: $lastOpenFileByProject,
                        onAskAgentAboutFile: { relativePath in
                            let projectName = manager.projects.first(where: { $0.id == manager.activeProjectId })?.name ?? "active project"
                            sharedModel.studioInitialPrompt = "Inspect `\(relativePath)` in \(projectName) and help me review or improve it."
                            sharedModel.activeStudioSection = .agent
                        },
                        onSendPromptToAgent: { prompt in
                            sharedModel.studioInitialPrompt = prompt
                            sharedModel.activeStudioSection = .agent
                        }
                    )
                    .navigationTitle("")
                    .navigationBarTitleDisplayMode(.inline)
                case .dumps:
                    LCDumpLibraryView(
                        showsDoneButton: false,
                        onAskAgent: { prompt in
                            sharedModel.studioInitialPrompt = prompt
                            sharedModel.activeStudioSection = .agent
                        },
                        initialDumpIdToOpen: pendingDumpIdToOpen,
                        onConsumedInitialDumpId: {
                            pendingDumpIdToOpen = nil
                        }
                    )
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
        .onChange(of: sharedModel.activeStudioSection) { _, newSection in
            navigationPath = NavigationPath()
            if newSection != .dumps {
                pendingDumpIdToOpen = nil
            }
        }
        .fullScreenCover(item: $sharedModel.activeDebugApp) { debugApp in
            LCDebugStudioView(appModel: debugApp)
        }
        .task {
            manager.buildBridge = LCStudioBuildManager.shared
            manager.ensureLoaded()
        }
        .onAppear {
            manager.ensureLoaded()
        }
    }
}

// MARK: - Studio IDE Helper Models

private enum LCStudioIDESheet: Identifiable {
    case newProject
    case newFile(projectId: String)
    case importGitHub
    case buildSettings(LCStudioProjectInfo)
    case sdkManager
    case share(URL)

    var id: String {
        switch self {
        case .newProject: return "newProject"
        case .newFile(let projectId): return "newFile::\(projectId)"
        case .importGitHub: return "importGitHub"
        case .buildSettings(let project): return "buildSettings::\(project.id)"
        case .sdkManager: return "sdkManager"
        case .share(let url): return "share::\(url.path)"
        }
    }
}

private enum LCStudioPendingDelete: Identifiable {
    case project(LCStudioProjectInfo)
    case file(String)

    var id: String {
        switch self {
        case .project(let project): return "project::\(project.id)"
        case .file(let path): return "file::\(path)"
        }
    }

    var title: String {
        switch self {
        case .project: return "Delete Studio Project?"
        case .file: return "Delete Source File?"
        }
    }
}

private enum LCStudioTrayTab: String, CaseIterable, Identifiable {
    case diagnostics
    case rawLog

    var id: String { rawValue }
}

private enum LCStudioProjectTemplate: String, CaseIterable, Identifiable {
    case swiftui
    case list
    case utility
    case module

    var id: String { rawValue }

    var title: String {
        switch self {
        case .swiftui: return "SwiftUI App"
        case .list: return "List / Data App"
        case .utility: return "Utility App"
        case .module: return "LiveContainer Module (.dylib)"
        }
    }

    var subtitle: String {
        switch self {
        case .swiftui: return "Modern SwiftUI entry point with Liquid Glass view scaffold."
        case .list: return "@Observable collection model with search, add, and swipe-to-delete."
        case .utility: return "Dashboard utility layout with interactive tools and metrics cards."
        case .module: return "Dynamic library (.dylib) hook entry point configured for Module builds."
        }
    }

    var systemImage: String {
        switch self {
        case .swiftui: return "sparkles.rectangle.stack"
        case .list: return "list.bullet.rectangle"
        case .utility: return "gauge.with.dots.needle.67percent"
        case .module: return "wrench.and.screwdriver"
        }
    }
}

// MARK: - Studio IDE Workspace

private struct LCStudioIDEWorkspaceView: View {
    @Binding var requestedFilePath: String?
    @Binding var lastOpenFileByProject: [String: String]
    let onAskAgentAboutFile: (String) -> Void
    let onSendPromptToAgent: (String) -> Void

    private let agentManager = LCAgentSessionManager.shared
    private let buildManager = LCStudioBuildManager.shared
    private let sdkManager = LCSDKManager.shared

    @State private var loadedProjectId: String?
    @State private var relativeFiles: [String] = []
    @State private var activeFilePath: String?
    @State private var editorContent = ""
    @State private var savedContentByFile: [String: String] = [:]
    @State private var dirtyBuffers: [String: String] = [:]
    @State private var jumpToLine: Int?
    @State private var activeBuildSettings = LCStudioBuildSettings()

    @State private var isDiagnosticsTrayExpanded = false
    @State private var activeTrayTab: LCStudioTrayTab = .diagnostics
    @State private var isExporting = false
    @State private var isImportingProject = false

    @State private var activeSheet: LCStudioIDESheet?
    @State private var showImportZipPicker = false
    @State private var pendingDelete: LCStudioPendingDelete?
    @State private var statusToast: String?
    @State private var errorMessage: String?
    @State private var fileLoadGeneration = 0

    private var activeProject: LCStudioProjectInfo? {
        if let activeId = agentManager.activeProjectId,
           let match = agentManager.projects.first(where: { $0.id == activeId }) {
            return match
        }
        return agentManager.projects.first
    }

    private var lastBuildResult: LCStudioBuildResult? {
        guard let projectId = activeProject?.id else { return nil }
        return buildManager.lastBuildByProject[projectId]
    }

    private var isBuildInfrastructureReady: Bool {
        let onDeviceReady = buildManager.toolchainAvailability.onDeviceFrameworkPresent
            && sdkManager.resolveSDK(version: activeBuildSettings.sdkVersion) != nil
        let remoteReady = !activeBuildSettings.remoteBuilderURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty

        switch activeBuildSettings.preferredBackend {
        case .onDevice:
            return onDeviceReady
        case .remoteBuilder:
            return remoteReady
        case .auto:
            return onDeviceReady || remoteReady
        }
    }

    private var activeFileDiagnostics: [LCStudioDiagnostic] {
        guard let projectId = activeProject?.id, let activeFilePath else { return [] }
        return buildManager.diagnostics(for: projectId, filePath: activeFilePath)
    }

    private var highestDiagnosticSeverityByFile: [String: LCStudioDiagnosticSeverity] {
        guard let result = lastBuildResult else { return [:] }
        var map: [String: LCStudioDiagnosticSeverity] = [:]
        for diag in result.diagnostics {
            guard let rawPath = diag.filePath, !rawPath.isEmpty else { continue }
            let matchedPath = resolveMatchingProjectFile(for: rawPath) ?? rawPath
            if let existing = map[matchedPath] {
                if severityRank(diag.severity) > severityRank(existing) {
                    map[matchedPath] = diag.severity
                }
            } else {
                map[matchedPath] = diag.severity
            }
        }
        return map
    }

    private var isActiveFileDirty: Bool {
        guard let activeFilePath else { return false }
        let baseline = savedContentByFile[activeFilePath] ?? ""
        return editorContent != baseline
    }

    private var dirtyFilePaths: Set<String> {
        var set = Set(dirtyBuffers.keys)
        if let activeFilePath, isActiveFileDirty {
            set.insert(activeFilePath)
        }
        return set
    }

    @ViewBuilder
    private var statusToastView: some View {
        if let statusToast {
            Text(statusToast)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
                .transition(.opacity)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            LCStudioIDEToolbarBar(
                projects: agentManager.projects,
                activeProject: activeProject,
                targetType: activeBuildSettings.targetType,
                isBuilding: buildManager.isBuilding,
                isExporting: isExporting,
                isImportingProject: isImportingProject,
                onSelectProject: { projectId in
                    switchToProject(id: projectId)
                },
                onCreateProject: {
                    flushAllDirtyBuffersToDisk(silent: true)
                    activeSheet = .newProject
                },
                onImportZip: {
                    flushAllDirtyBuffersToDisk(silent: true)
                    showImportZipPicker = true
                },
                onImportGitHub: {
                    flushAllDirtyBuffersToDisk(silent: true)
                    activeSheet = .importGitHub
                },
                onExportProjectZip: {
                    Task { await exportProjectZip() }
                },
                onRequestDeleteProject: { project in
                    pendingDelete = .project(project)
                },
                onBuild: { mode in
                    Task { await triggerBuild(launchMode: mode) }
                },
                onCancelBuild: {
                    buildManager.cancelBuild()
                },
                onExportIPA: {
                    Task { await exportIPA() }
                },
                onOpenBuildSettings: {
                    if let project = activeProject {
                        activeSheet = .buildSettings(project)
                    }
                },
                onOpenSDKManager: { activeSheet = .sdkManager }
            )

            if let project = activeProject {
                LCStudioFileTabStrip(
                    files: relativeFiles,
                    activeFilePath: activeFilePath,
                    dirtyFiles: dirtyFilePaths,
                    diagnosticSeverityByFile: highestDiagnosticSeverityByFile,
                    onSelectFile: { path in
                        selectFile(path)
                    },
                    onCreateFile: { activeSheet = .newFile(projectId: project.id) },
                    onSaveFile: { path in
                        saveFile(relativePath: path)
                    },
                    onRevertFile: { path in
                        revertFile(relativePath: path)
                    },
                    onAskAgentAboutFile: { path in
                        flushAllDirtyBuffersToDisk(silent: true)
                        onAskAgentAboutFile(path)
                    },
                    onRequestDeleteFile: { path in
                        guard path.lowercased() != "project.json" else { return }
                        pendingDelete = .file(path)
                    }
                )

                Divider()

                Group {
                    if let activeFilePath {
                        VStack(spacing: 0) {
                            LCStudioEditorMetaBar(
                                filePath: activeFilePath,
                                sdkVersion: activeBuildSettings.sdkVersion,
                                minimumIOSVersion: activeBuildSettings.minimumIOSVersion,
                                isDirty: isActiveFileDirty,
                                isAgentRunning: agentManager.isRunning,
                                onSave: { saveFile(relativePath: activeFilePath) },
                                onRevert: { revertFile(relativePath: activeFilePath) },
                                onTapSDKBadge: { activeSheet = .buildSettings(project) },
                                onAskAgent: {
                                    flushAllDirtyBuffersToDisk(silent: true)
                                    onAskAgentAboutFile(activeFilePath)
                                }
                            )

                            LCStudioCodeEditorView(
                                text: $editorContent,
                                filePath: activeFilePath,
                                diagnostics: activeFileDiagnostics,
                                jumpToLine: $jumpToLine,
                                isEditable: !agentManager.isRunning,
                                readOnlyLabel: "Agent Editing — Read Only",
                                onSaveShortcut: {
                                    saveFile(relativePath: activeFilePath)
                                },
                                onBeginEditing: {
                                    if isDiagnosticsTrayExpanded {
                                        withAnimation(.snappy(duration: 0.2)) {
                                            isDiagnosticsTrayExpanded = false
                                        }
                                    }
                                }
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else {
                        LCStudioIDEEmptyFilesView {
                            activeSheet = .newFile(projectId: project.id)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .bottom) {
                    statusToastView
                        .padding(.bottom, 12)
                }

                LCStudioDiagnosticsTray(
                    projectName: project.name,
                    sdkVersion: activeBuildSettings.sdkVersion,
                    minimumIOSVersion: activeBuildSettings.minimumIOSVersion,
                    targetDisplayName: activeBuildSettings.targetType.displayName,
                    isBuilding: buildManager.isBuilding,
                    buildStatus: buildManager.buildStatus,
                    buildResult: lastBuildResult,
                    isInfrastructureReady: isBuildInfrastructureReady,
                    isExpanded: $isDiagnosticsTrayExpanded,
                    activeTab: $activeTrayTab,
                    onTapDiagnostic: { diagnostic in
                        jumpToDiagnostic(diagnostic)
                    },
                    onAskAgentToFix: {
                        askAgentToFixBuildErrors()
                    },
                    onOpenBuildSettings: {
                        activeSheet = .buildSettings(project)
                    },
                    onOpenSDKManager: {
                        activeSheet = .sdkManager
                    },
                    onCopyRawLog: { log in
                        UIPasteboard.general.string = log
                        statusToast = "Copied build log"
                    }
                )
            } else {
                LCStudioIDEEmptyProjectsView(
                    onCreateProject: { activeSheet = .newProject },
                    onImportZip: { showImportZipPicker = true },
                    onImportGitHub: { activeSheet = .importGitHub }
                )
                .overlay(alignment: .bottom) {
                    statusToastView
                        .padding(.bottom, 16)
                }
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .newProject:
                LCStudioNewProjectSheet { name, template in
                    createProject(name: name, template: template)
                }
            case .newFile(let projectId):
                LCStudioNewFileSheet(projectId: projectId) { createdRelativePath in
                    reloadFiles(selecting: createdRelativePath)
                }
            case .importGitHub:
                LCStudioGitHubImportSheet { importedProject in
                    agentManager.reloadAll()
                    agentManager.selectProject(id: importedProject.id)
                    handleProjectChanged()
                    statusToast = "Imported \(importedProject.name)"
                }
            case .buildSettings(let project):
                LCStudioBuildSettingsView(
                    project: project,
                    showsDoneButton: true,
                    onSettingsSaved: { updated in
                        activeBuildSettings = updated
                    }
                )
            case .sdkManager:
                LCSDKManagerView(showsDoneButton: true)
            case .share(let url):
                ActivityViewController(activityItems: [url])
                    .presentationDetents([.medium, .large])
            }
        }
        .fileImporter(
            isPresented: $showImportZipPicker,
            allowedContentTypes: [.zip, .archive],
            allowsMultipleSelection: false
        ) { result in
            handleImportProjectZipResult(result)
        }
        .confirmationDialog(
            pendingDelete?.title ?? "Confirm Delete",
            item: $pendingDelete,
            titleVisibility: .visible
        ) { target in
            switch target {
            case .project(let project):
                Button("Delete \"\(project.name)\"", role: .destructive) {
                    deleteProject(project)
                }
            case .file(let filePath):
                Button("Delete \(LCAgentDisplayHelpers.fileDisplayName(for: filePath))", role: .destructive) {
                    deleteFile(relativePath: filePath)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            switch target {
            case .project(let project):
                Text("This permanently deletes \"\(project.name)\" and all source files inside its StudioProjects folder.")
            case .file(let filePath):
                Text("This permanently removes `\(filePath)` from the active project.")
            }
        }
        .alert("Studio IDE", item: $errorMessage) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .task {
            await agentManager.waitUntilLoaded()
            syncActiveProjectAndFiles()
            openRequestedFileIfNeeded()
        }
        .onAppear {
            agentManager.ensureLoaded()
            sdkManager.reloadSDKs()
            buildManager.refreshToolchainAvailability()
            syncActiveProjectAndFiles()
            openRequestedFileIfNeeded()
        }
        .onDisappear {
            flushAllDirtyBuffersToDisk(silent: true)
        }
        .onChange(of: agentManager.activeProjectId) { _, _ in
            handleProjectChanged()
        }
        .onChange(of: agentManager.projects) { _, _ in
            reloadFiles(selecting: activeFilePath)
        }
        .onChange(of: agentManager.isRunning) { wasRunning, isNowRunning in
            // Refresh disk files after the AI Agent completes an edit pass.
            if wasRunning && !isNowRunning {
                reloadFilesFromDiskAfterAgentRun()
            }
        }
        .onChange(of: requestedFilePath) { _, _ in
            openRequestedFileIfNeeded()
        }
        .onChange(of: editorContent) { _, newValue in
            guard let activeFilePath else { return }
            let baseline = savedContentByFile[activeFilePath] ?? ""
            if newValue == baseline {
                dirtyBuffers.removeValue(forKey: activeFilePath)
            } else {
                dirtyBuffers[activeFilePath] = newValue
            }
        }
        .task(id: statusToast) {
            guard statusToast != nil else { return }
            try? await Task.sleep(for: .seconds(2.2))
            statusToast = nil
        }
    }

    // MARK: - Project & File Loading

    private func syncActiveProjectAndFiles() {
        if agentManager.activeProjectId == nil, let first = agentManager.projects.first {
            agentManager.selectProject(id: first.id)
        }
        handleProjectChanged()
    }

    private func switchToProject(id projectId: String) {
        guard projectId != agentManager.activeProjectId else { return }
        flushAllDirtyBuffersToDisk(forProjectId: loadedProjectId, silent: true)
        agentManager.selectProject(id: projectId)
    }

    private func handleProjectChanged() {
        if let previousProjectId = loadedProjectId, previousProjectId != activeProject?.id {
            flushAllDirtyBuffersToDisk(forProjectId: previousProjectId, silent: true)
        }
        dirtyBuffers.removeAll()
        savedContentByFile.removeAll()
        activeFilePath = nil
        editorContent = ""

        guard let project = activeProject else {
            loadedProjectId = nil
            relativeFiles = []
            activeBuildSettings = LCStudioBuildSettings()
            return
        }

        loadedProjectId = project.id
        activeBuildSettings = buildManager.loadSettings(for: project.id)
        reloadFiles(selecting: lastOpenFileByProject[project.id])
    }

    private func reloadFiles(selecting preferredPath: String?) {
        guard let projectId = activeProject?.id else {
            relativeFiles = []
            activeFilePath = nil
            editorContent = ""
            return
        }

        let listed = Self.prioritizedProjectFiles(
            LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        )
        relativeFiles = listed

        if let preferredPath, listed.contains(preferredPath) {
            selectFile(preferredPath, forceReloadIfClean: false)
        } else if let current = activeFilePath, listed.contains(current) {
            selectFile(current, forceReloadIfClean: false)
        } else if let defaultFile = Self.defaultOpenFile(from: listed) {
            selectFile(defaultFile, forceReloadIfClean: true)
        } else {
            activeFilePath = nil
            editorContent = ""
        }
    }

    private func reloadFilesFromDiskAfterAgentRun() {
        guard let projectId = activeProject?.id else { return }
        activeBuildSettings = buildManager.loadSettings(for: projectId)
        let listed = Self.prioritizedProjectFiles(
            LCStudioProjectStore.listRelativeFiles(projectId: projectId)
        )
        relativeFiles = listed

        if let current = activeFilePath, listed.contains(current) {
            if dirtyBuffers[current] == nil {
                loadFileFromDisk(relativePath: current, projectId: projectId)
            }
        } else if let defaultFile = Self.defaultOpenFile(from: listed) {
            selectFile(defaultFile, forceReloadIfClean: true)
        }
    }

    private func stashCurrentEditorBufferIfNeeded(switchingTo nextPath: String) {
        if let current = activeFilePath, current != nextPath {
            let baseline = savedContentByFile[current] ?? ""
            if editorContent != baseline {
                dirtyBuffers[current] = editorContent
            } else {
                dirtyBuffers.removeValue(forKey: current)
            }
        }
    }

    private func selectFile(_ relativePath: String, forceReloadIfClean: Bool = false) {
        guard let projectId = activeProject?.id else { return }

        if let unsaved = dirtyBuffers[relativePath] {
            if let existing = savedContentByFile[relativePath] {
                stashCurrentEditorBufferIfNeeded(switchingTo: relativePath)
                savedContentByFile[relativePath] = existing
                activeFilePath = relativePath
                lastOpenFileByProject[projectId] = relativePath
                editorContent = unsaved
                return
            }
            stashCurrentEditorBufferIfNeeded(switchingTo: relativePath)
            fileLoadGeneration &+= 1
            let generation = fileLoadGeneration
            Task { @MainActor in
                do {
                    let baseline = try await readFileText(projectId: projectId, relativePath: relativePath)
                    guard generation == fileLoadGeneration, activeProject?.id == projectId else { return }
                    savedContentByFile[relativePath] = baseline
                    activeFilePath = relativePath
                    lastOpenFileByProject[projectId] = relativePath
                    editorContent = dirtyBuffers[relativePath] ?? unsaved
                } catch {
                    guard generation == fileLoadGeneration else { return }
                    statusToast = "Cannot edit \(LCAgentDisplayHelpers.fileDisplayName(for: relativePath)): binary or non-UTF-8 file"
                }
            }
            return
        }

        let needsDiskRead = forceReloadIfClean || savedContentByFile[relativePath] == nil
        if !needsDiskRead {
            let loadedText = savedContentByFile[relativePath] ?? ""
            stashCurrentEditorBufferIfNeeded(switchingTo: relativePath)
            dirtyBuffers.removeValue(forKey: relativePath)
            activeFilePath = relativePath
            lastOpenFileByProject[projectId] = relativePath
            editorContent = loadedText
            return
        }

        stashCurrentEditorBufferIfNeeded(switchingTo: relativePath)
        fileLoadGeneration &+= 1
        let generation = fileLoadGeneration
        Task { @MainActor in
            do {
                let loadedText = try await readFileText(projectId: projectId, relativePath: relativePath)
                guard generation == fileLoadGeneration, activeProject?.id == projectId else { return }
                savedContentByFile[relativePath] = loadedText
                dirtyBuffers.removeValue(forKey: relativePath)
                activeFilePath = relativePath
                lastOpenFileByProject[projectId] = relativePath
                editorContent = loadedText
            } catch {
                guard generation == fileLoadGeneration else { return }
                statusToast = "Cannot edit \(LCAgentDisplayHelpers.fileDisplayName(for: relativePath)): binary or non-UTF-8 file"
            }
        }
    }

    private func loadFileFromDisk(relativePath: String, projectId: String) {
        fileLoadGeneration &+= 1
        let generation = fileLoadGeneration
        Task { @MainActor in
            do {
                let loaded = try await readFileText(projectId: projectId, relativePath: relativePath)
                guard generation == fileLoadGeneration, activeProject?.id == projectId else { return }
                savedContentByFile[relativePath] = loaded
                dirtyBuffers.removeValue(forKey: relativePath)
                if activeFilePath == relativePath {
                    editorContent = loaded
                }
            } catch {
                guard generation == fileLoadGeneration else { return }
                statusToast = "Cannot read \(LCAgentDisplayHelpers.fileDisplayName(for: relativePath)): \(error.localizedDescription)"
            }
        }
    }

    private nonisolated static func readFileTextOffMain(projectId: String, relativePath: String) throws -> String {
        let url = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relativePath)
        let data = try Data(contentsOf: url)
        guard let decoded = String(data: data, encoding: .utf8), !decoded.contains("\0") else {
            throw NSError(
                domain: "LCStudioIDE",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Binary or non-UTF-8 file cannot be edited as text."]
            )
        }
        return decoded
    }

    private func readFileText(projectId: String, relativePath: String) async throws -> String {
        try await lcRunOffMain {
            try Self.readFileTextOffMain(projectId: projectId, relativePath: relativePath)
        }
    }

    private func saveFile(relativePath: String) {
        guard let projectId = loadedProjectId ?? activeProject?.id else { return }
        let textToSave: String
        if relativePath == activeFilePath {
            textToSave = editorContent
        } else if let buffered = dirtyBuffers[relativePath] {
            textToSave = buffered
        } else {
            return
        }

        Task { @MainActor in
            do {
                try await lcRunOffMain {
                    let url = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relativePath)
                    try textToSave.write(to: url, atomically: true, encoding: .utf8)
                    LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
                }
                if (loadedProjectId ?? activeProject?.id) == projectId {
                    savedContentByFile[relativePath] = textToSave
                    let currentValue = (relativePath == activeFilePath) ? editorContent : dirtyBuffers[relativePath]
                    if currentValue == textToSave {
                        dirtyBuffers.removeValue(forKey: relativePath)
                    }
                }
                statusToast = "Saved \(LCAgentDisplayHelpers.fileDisplayName(for: relativePath))"
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func revertFile(relativePath: String) {
        guard let projectId = activeProject?.id else { return }
        dirtyBuffers.removeValue(forKey: relativePath)
        loadFileFromDisk(relativePath: relativePath, projectId: projectId)
        statusToast = "Reverted \(LCAgentDisplayHelpers.fileDisplayName(for: relativePath))"
    }

    private func flushAllDirtyBuffersToDisk(forProjectId explicitProjectId: String? = nil, silent: Bool) {
        guard let projectId = explicitProjectId ?? loadedProjectId ?? activeProject?.id else { return }
        var toWrite = dirtyBuffers
        if let activeFilePath, isActiveFileDirty {
            toWrite[activeFilePath] = editorContent
        }
        guard !toWrite.isEmpty else { return }
        let snapshot = toWrite

        Task { @MainActor in
            await writeDirtySnapshotToDisk(snapshot, projectId: projectId, silent: silent)
        }
    }

    private func flushAllDirtyBuffersToDiskAsync(forProjectId explicitProjectId: String? = nil, silent: Bool) async {
        guard let projectId = explicitProjectId ?? loadedProjectId ?? activeProject?.id else { return }
        var toWrite = dirtyBuffers
        if let activeFilePath, isActiveFileDirty {
            toWrite[activeFilePath] = editorContent
        }
        guard !toWrite.isEmpty else { return }
        await writeDirtySnapshotToDisk(toWrite, projectId: projectId, silent: silent)
    }

    private func writeDirtySnapshotToDisk(
        _ snapshot: [String: String],
        projectId: String,
        silent: Bool
    ) async {
        let failures = await Task.detached(priority: .userInitiated) {
            Self.writeBuffersOffMain(snapshot, projectId: projectId)
        }.value

        if (loadedProjectId ?? activeProject?.id) == projectId {
            for (path, text) in snapshot where failures[path] == nil {
                savedContentByFile[path] = text
                let currentValue = (path == activeFilePath) ? editorContent : dirtyBuffers[path]
                if currentValue == text {
                    dirtyBuffers.removeValue(forKey: path)
                }
            }
        }
        if !silent, let firstFailure = failures.first {
            errorMessage = "Could not save \(firstFailure.key): \(firstFailure.value)"
        }
    }

    private nonisolated static func writeBuffersOffMain(
        _ buffers: [String: String],
        projectId: String
    ) -> [String: String] {
        var failures: [String: String] = [:]
        var wroteAny = false
        for (path, text) in buffers {
            do {
                let url = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: path)
                try text.write(to: url, atomically: true, encoding: .utf8)
                wroteAny = true
            } catch {
                failures[path] = error.localizedDescription
            }
        }
        if wroteAny {
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
        }
        return failures
    }

    private func deleteFile(relativePath: String) {
        guard relativePath.lowercased() != "project.json" else {
            errorMessage = "`project.json` is required by LiveContainer Studio and cannot be deleted."
            return
        }
        guard let projectId = activeProject?.id else { return }
        do {
            let url = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: relativePath)
            try FileManager.default.removeItem(at: url)
            dirtyBuffers.removeValue(forKey: relativePath)
            savedContentByFile.removeValue(forKey: relativePath)
            if lastOpenFileByProject[projectId] == relativePath {
                lastOpenFileByProject.removeValue(forKey: projectId)
            }
            if activeFilePath == relativePath {
                activeFilePath = nil
                editorContent = ""
            }
            reloadFiles(selecting: nil)
            statusToast = "Deleted \(LCAgentDisplayHelpers.fileDisplayName(for: relativePath))"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openRequestedFileIfNeeded() {
        guard let path = requestedFilePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty,
              activeProject != nil else {
            return
        }
        requestedFilePath = nil
        let normalized = path.hasPrefix("/") ? String(path.dropFirst()) : path
        if let matched = resolveMatchingProjectFile(for: normalized) {
            selectFile(matched, forceReloadIfClean: true)
        } else {
            reloadFiles(selecting: normalized)
        }
    }

    // MARK: - Build, Diagnostics, Export & Import

    private func triggerBuild(launchMode: LCStudioLaunchMode) async {
        guard let project = activeProject, !buildManager.isBuilding else { return }
        await flushAllDirtyBuffersToDiskAsync(silent: false)
        activeBuildSettings = buildManager.loadSettings(for: project.id)

        let result = await buildManager.build(projectId: project.id, launchMode: launchMode)
        let isCancelled = !result.succeeded && result.errorCount == 0 && result.rawLog == "Build cancelled by user."
        if isCancelled {
            statusToast = "Build cancelled"
        } else if !result.succeeded || !result.diagnostics.isEmpty {
            activeTrayTab = result.diagnostics.isEmpty ? .rawLog : .diagnostics
            isDiagnosticsTrayExpanded = true
        } else {
            statusToast = result.summaryText
        }
    }

    private func exportIPA() async {
        guard let project = activeProject, !isExporting else { return }
        await flushAllDirtyBuffersToDiskAsync(silent: false)
        isExporting = true
        defer { isExporting = false }

        do {
            let ipaURL: URL = try await buildManager.exportIPA(projectId: project.id)
            activeSheet = .share(ipaURL)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func exportProjectZip() async {
        guard let project = activeProject, !isExporting else { return }
        await flushAllDirtyBuffersToDiskAsync(silent: false)
        isExporting = true
        defer { isExporting = false }

        do {
            let zipURL = try await buildManager.exportProjectZip(projectId: project.id)
            activeSheet = .share(zipURL)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func handleImportProjectZipResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let sourceURL = urls.first else { return }
            Task {
                isImportingProject = true
                defer { isImportingProject = false }
                let didAccess = sourceURL.startAccessingSecurityScopedResource()
                defer {
                    if didAccess { sourceURL.stopAccessingSecurityScopedResource() }
                }
                do {
                    await flushAllDirtyBuffersToDiskAsync(silent: true)
                    let imported = try await buildManager.importProjectZip(from: sourceURL)
                    agentManager.reloadAll()
                    agentManager.selectProject(id: imported.id)
                    handleProjectChanged()
                    statusToast = "Imported \(imported.name)"
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    private func jumpToDiagnostic(_ diagnostic: LCStudioDiagnostic) {
        if let rawPath = diagnostic.filePath, !rawPath.isEmpty {
            if let matched = resolveMatchingProjectFile(for: rawPath) {
                selectFile(matched)
            }
        }
        if let line = diagnostic.line, line > 0 {
            jumpToLine = line
        }
    }

    private func askAgentToFixBuildErrors() {
        guard let project = activeProject, let result = lastBuildResult else { return }
        flushAllDirtyBuffersToDisk(silent: true)

        let errorDiagnostics = result.diagnostics.filter { $0.severity == .error }
        let selectedDiagnostics = errorDiagnostics.isEmpty ? result.diagnostics : errorDiagnostics

        var lines: [String] = [
            "The Studio IDE build failed for project **\(project.name)** (SDK iOS \(result.sdkVersion), min iOS \(result.minimumIOSVersion), backend: \(result.backendUsed)).",
            "Please inspect the affected source files and fix the compiler/linker issues, then verify the build succeeds."
        ]

        if let activeFilePath {
            lines.append("Currently open file in editor: `\(activeFilePath)`")
        }

        if !selectedDiagnostics.isEmpty {
            lines.append("\nCompiler Diagnostics (\(selectedDiagnostics.count)):")
            for (index, diag) in selectedDiagnostics.prefix(25).enumerated() {
                let loc = diag.locationText ?? "(project-wide)"
                lines.append("\(index + 1). [\(diag.severity.displayName.uppercased())] `\(loc)` — \(diag.message)")
            }
            if selectedDiagnostics.count > 25 {
                lines.append("… and \(selectedDiagnostics.count - 25) additional diagnostic(s).")
            }
        } else if !result.rawLog.isEmpty {
            let tail = LCAgentDisplayHelpers.tailLines(of: result.rawLog, maxLines: 40)
            lines.append("\nBuild Log Tail:\n```\n\(tail)\n```")
        }

        onSendPromptToAgent(lines.joined(separator: "\n"))
    }

    // MARK: - Project Creation & Templates

    private func createProject(name: String, template: LCStudioProjectTemplate) {
        flushAllDirtyBuffersToDisk(silent: true)
        do {
            let project = try agentManager.createProject(name: name, template: template.rawValue)
            applyTemplateScaffoldIfNeeded(project: project, template: template)
            handleProjectChanged()
            statusToast = "Created \(project.name)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func applyTemplateScaffoldIfNeeded(project: LCStudioProjectInfo, template: LCStudioProjectTemplate) {
        var settings = buildManager.loadSettings(for: project.id)
        if let defaultSDK = sdkManager.resolveSDK(version: sdkManager.defaultSDKVersion) {
            settings.sdkVersion = defaultSDK.version
        }

        switch template {
        case .swiftui:
            settings.targetType = .app
            buildManager.saveSettings(settings, for: project.id)

        case .list:
            settings.targetType = .app
            buildManager.saveSettings(settings, for: project.id)
            let listSource = """
            import SwiftUI
            import Observation

            struct StudioNoteItem: Identifiable, Codable, Equatable {
                let id: UUID
                var title: String
                var createdAt: Date

                init(id: UUID = UUID(), title: String, createdAt: Date = Date()) {
                    self.id = id
                    self.title = title
                    self.createdAt = createdAt
                }
            }

            @MainActor
            @Observable
            final class StudioNoteStore {
                var items: [StudioNoteItem] = [
                    StudioNoteItem(title: "Welcome to \(project.name)"),
                    StudioNoteItem(title: "Tap + to add a new item")
                ]

                func add(title: String) {
                    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    items.insert(StudioNoteItem(title: trimmed), at: 0)
                }

                func delete(at offsets: IndexSet) {
                    items.remove(atOffsets: offsets)
                }
            }

            struct ContentView: View {
                @State private var store = StudioNoteStore()
                @State private var draftTitle = ""
                @State private var searchText = ""

                private var filteredItems: [StudioNoteItem] {
                    let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !query.isEmpty else { return store.items }
                    return store.items.filter { $0.title.localizedCaseInsensitiveContains(query) }
                }

                var body: some View {
                    NavigationStack {
                        List {
                            Section("New Item") {
                                HStack {
                                    TextField("Add item…", text: $draftTitle)
                                    Button("Add") {
                                        store.add(title: draftTitle)
                                        draftTitle = ""
                                    }
                                    .disabled(draftTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                }
                            }

                            Section("Items (\\(filteredItems.count))") {
                                ForEach(filteredItems) { item in
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title)
                                            .font(.body)
                                        Text(item.createdAt, format: .dateTime.month().day().hour().minute())
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .onDelete(perform: store.delete)
                            }
                        }
                        .searchable(text: $searchText, prompt: "Filter items")
                        .navigationTitle("\(project.name)")
                    }
                }
            }
            """
            if let url = try? LCStudioProjectStore.resolveSafePath(projectId: project.id, relativePath: "Sources/ContentView.swift") {
                try? listSource.write(to: url, atomically: true, encoding: .utf8)
            }

        case .utility:
            settings.targetType = .app
            buildManager.saveSettings(settings, for: project.id)
            let utilitySource = """
            import SwiftUI

            struct ContentView: View {
                @State private var inputValue: Double = 42
                @State private var isMetric = true

                private var convertedValue: Double {
                    isMetric ? (inputValue * 9.0 / 5.0) + 32.0 : (inputValue - 32.0) * 5.0 / 9.0
                }

                var body: some View {
                    NavigationStack {
                        Form {
                            Section("Quick Converter") {
                                Picker("Mode", selection: $isMetric) {
                                    Text("°C → °F").tag(true)
                                    Text("°F → °C").tag(false)
                                }
                                .pickerStyle(.segmented)

                                Slider(value: $inputValue, in: -40...120, step: 1)

                                HStack {
                                    Text("Input")
                                    Spacer()
                                    Text("\\(Int(inputValue))\\(isMetric ? "°C" : "°F")")
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }

                                HStack {
                                    Text("Converted")
                                    Spacer()
                                    Text("\\(convertedValue, format: .number.precision(.fractionLength(1)))\\(isMetric ? "°F" : "°C")")
                                        .font(.headline.monospacedDigit())
                                }
                            }
                        }
                        .navigationTitle("\(project.name)")
                    }
                }
            }
            """
            if let url = try? LCStudioProjectStore.resolveSafePath(projectId: project.id, relativePath: "Sources/ContentView.swift") {
                try? utilitySource.write(to: url, atomically: true, encoding: .utf8)
            }

        case .module:
            settings.targetType = .moduleDylib
            buildManager.saveSettings(settings, for: project.id)
            for starterPath in ["Sources/App.swift", "Sources/ContentView.swift"] {
                if let starterURL = try? LCStudioProjectStore.resolveSafePath(projectId: project.id, relativePath: starterPath),
                   FileManager.default.fileExists(atPath: starterURL.path) {
                    try? FileManager.default.removeItem(at: starterURL)
                }
            }
            let moduleSource = """
            //
            //  ModuleEntry.swift
            //  \(project.name) (LiveContainer Module .dylib)
            //

            import Foundation
            import ObjectiveC.runtime

            @_cdecl("LCModuleInitialize")
            public func LCModuleInitialize() {
                let bundleId = Bundle.main.bundleIdentifier ?? "unknown"
                NSLog("[\\(bundleId)] \(project.name) module loaded via LiveContainer Studio.")
            }
            """
            if let moduleURL = try? LCStudioProjectStore.resolveSafePath(projectId: project.id, relativePath: "Sources/ModuleEntry.swift") {
                try? moduleSource.write(to: moduleURL, atomically: true, encoding: .utf8)
            }
        }
    }

    private func deleteProject(_ project: LCStudioProjectInfo) {
        do {
            if loadedProjectId == project.id {
                dirtyBuffers.removeAll()
                savedContentByFile.removeAll()
                activeFilePath = nil
                editorContent = ""
                loadedProjectId = nil
            }
            lastOpenFileByProject.removeValue(forKey: project.id)
            try agentManager.deleteProject(id: project.id)
            handleProjectChanged()
            statusToast = "Deleted \(project.name)"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Helpers

    private func resolveMatchingProjectFile(for candidatePath: String) -> String? {
        if relativeFiles.contains(candidatePath) {
            return candidatePath
        }
        let cleaned = candidatePath.hasPrefix("./") ? String(candidatePath.dropFirst(2)) : candidatePath
        if relativeFiles.contains(cleaned) {
            return cleaned
        }
        if let suffixMatch = relativeFiles.first(where: { cleaned.hasSuffix("/" + $0) || $0.hasSuffix("/" + cleaned) }) {
            return suffixMatch
        }
        let targetName = LCAgentDisplayHelpers.fileDisplayName(for: cleaned)
        return relativeFiles.first(where: { LCAgentDisplayHelpers.fileDisplayName(for: $0) == targetName })
    }

    private func severityRank(_ severity: LCStudioDiagnosticSeverity) -> Int {
        switch severity {
        case .error: return 3
        case .warning: return 2
        case .note: return 1
        }
    }

    private static func prioritizedProjectFiles(_ files: [String]) -> [String] {
        files.sorted { lhs, rhs in
            let lhsRank = fileOrderRank(lhs)
            let rhsRank = fileOrderRank(rhs)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }
    }

    private static func fileOrderRank(_ path: String) -> Int {
        if path.hasPrefix("Sources/") { return 0 }
        if path.hasSuffix(".swift") || path.hasSuffix(".m") || path.hasSuffix(".h") { return 1 }
        if path.hasPrefix("Tests/") { return 2 }
        if path.hasPrefix("Resources/") { return 3 }
        if path == "project.json" { return 5 }
        return 4
    }

    private static func defaultOpenFile(from files: [String]) -> String? {
        if let contentView = files.first(where: { $0.hasSuffix("ContentView.swift") }) {
            return contentView
        }
        if let moduleEntry = files.first(where: { $0.hasSuffix("ModuleEntry.swift") || $0.hasSuffix("TweakEntry.swift") }) {
            return moduleEntry
        }
        if let firstSwift = files.first(where: { $0.hasSuffix(".swift") }) {
            return firstSwift
        }
        return files.first
    }
}

// MARK: - Top IDE Toolbar

private struct LCStudioIDEToolbarBar: View {
    let projects: [LCStudioProjectInfo]
    let activeProject: LCStudioProjectInfo?
    let targetType: LCStudioTargetType
    let isBuilding: Bool
    let isExporting: Bool
    let isImportingProject: Bool
    let onSelectProject: (String) -> Void
    let onCreateProject: () -> Void
    let onImportZip: () -> Void
    let onImportGitHub: () -> Void
    let onExportProjectZip: () -> Void
    let onRequestDeleteProject: (LCStudioProjectInfo) -> Void
    let onBuild: (LCStudioLaunchMode) -> Void
    let onCancelBuild: () -> Void
    let onExportIPA: () -> Void
    let onOpenBuildSettings: () -> Void
    let onOpenSDKManager: () -> Void

    private var buildActionAccessibilityLabel: String {
        switch targetType {
        case .app: return "Build iOS App"
        case .moduleDylib: return "Build and Install Module Dylib"
        case .swiftTests: return "Build Swift Tests"
        }
    }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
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
                    Button("Import Project ZIP…", systemImage: "doc.zipper", action: onImportZip)
                    Button("Import from GitHub…", systemImage: "arrow.down.circle", action: onImportGitHub)

                    if let activeProject {
                        Divider()
                        Button("Export Project ZIP…", systemImage: "square.and.arrow.up", action: onExportProjectZip)
                        Button("Build Settings…", systemImage: "slider.horizontal.3", action: onOpenBuildSettings)
                        Button("iOS SDK Manager…", systemImage: "cpu", action: onOpenSDKManager)
                        Divider()
                        Button("Delete \"\(activeProject.name)\"…", systemImage: "trash", role: .destructive) {
                            onRequestDeleteProject(activeProject)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isImportingProject {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "folder.fill")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        }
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
                    .frame(minHeight: 44)
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .contentShape(Capsule())
                }
                .accessibilityLabel("Active Studio Project: \(activeProject?.name ?? "None")")

                Spacer(minLength: 4)

                HStack(spacing: 2) {
                    if activeProject != nil {
                        if isBuilding {
                            Button(action: onCancelBuild) {
                                Image(systemName: "stop.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.red)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel("Stop Build")
                        } else {
                            Button {
                                onBuild(.buildOnly)
                            } label: {
                                Image(systemName: "hammer.fill")
                                    .font(.subheadline)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(buildActionAccessibilityLabel)

                            if targetType == .app {
                                Button {
                                    onBuild(.installAndMultitask)
                                } label: {
                                    Image(systemName: "play.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(.green)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel("Build and Run in Multitask")

                                Button {
                                    onBuild(.installAndDebugStudio)
                                } label: {
                                    Image(systemName: "ladybug.fill")
                                        .font(.subheadline)
                                        .foregroundStyle(.orange)
                                        .frame(minWidth: 44, minHeight: 44)
                                        .contentShape(Rectangle())
                                }
                                .accessibilityLabel("Build and Launch in Debug Studio")
                            }
                        }
                    }

                    Menu {
                        if activeProject != nil {
                            if targetType == .app {
                                Button(action: onExportIPA) {
                                    Label(
                                        isExporting ? "Exporting IPA…" : "Export Standalone IPA…",
                                        systemImage: "square.and.arrow.up"
                                    )
                                }
                                .disabled(isBuilding || isExporting)
                            }

                            Button(action: onExportProjectZip) {
                                Label("Export Project ZIP…", systemImage: "doc.zipper")
                            }
                            .disabled(isExporting)

                            Divider()

                            Button(action: onOpenBuildSettings) {
                                Label("Build Settings…", systemImage: "slider.horizontal.3")
                            }
                        }

                        Button(action: onOpenSDKManager) {
                            Label("iOS SDK Manager…", systemImage: "cpu")
                        }
                    } label: {
                        Group {
                            if isExporting {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: "ellipsis.circle")
                                    .font(.subheadline.weight(.medium))
                            }
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("More IDE Actions")
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 4)
                .glassEffect(.regular, in: .capsule)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }
}

// MARK: - Horizontal File Tab Strip

private struct LCStudioFileTabStrip: View {
    let files: [String]
    let activeFilePath: String?
    let dirtyFiles: Set<String>
    let diagnosticSeverityByFile: [String: LCStudioDiagnosticSeverity]
    let onSelectFile: (String) -> Void
    let onCreateFile: () -> Void
    let onSaveFile: (String) -> Void
    let onRevertFile: (String) -> Void
    let onAskAgentAboutFile: (String) -> Void
    let onRequestDeleteFile: (String) -> Void

    private var duplicateFileNames: Set<String> {
        var counts: [String: Int] = [:]
        for path in files {
            counts[LCAgentDisplayHelpers.fileDisplayName(for: path), default: 0] += 1
        }
        return Set(counts.filter { $0.value > 1 }.keys)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(files, id: \.self) { path in
                        let baseName = LCAgentDisplayHelpers.fileDisplayName(for: path)
                        let displayLabel = duplicateFileNames.contains(baseName) ? path : baseName
                        let isSelected = path == activeFilePath
                        let isDirty = dirtyFiles.contains(path)
                        let severity = diagnosticSeverityByFile[path]
                        let isProtectedManifest = path.lowercased() == "project.json"

                        LCStudioFileTabPill(
                            filePath: path,
                            displayLabel: displayLabel,
                            isSelected: isSelected,
                            isDirty: isDirty,
                            diagnosticSeverity: severity,
                            onTap: { onSelectFile(path) }
                        )
                        .id(path)
                        .contextMenu {
                            Button {
                                onAskAgentAboutFile(path)
                            } label: {
                                Label("Ask Agent About File", systemImage: "sparkles")
                            }

                            if isDirty {
                                Button {
                                    onSaveFile(path)
                                } label: {
                                    Label("Save File", systemImage: "square.and.arrow.down")
                                }

                                Button {
                                    onRevertFile(path)
                                } label: {
                                    Label("Revert Changes", systemImage: "arrow.uturn.backward")
                                }
                            }

                            if !isProtectedManifest {
                                Divider()

                                Button(role: .destructive) {
                                    onRequestDeleteFile(path)
                                } label: {
                                    Label("Delete File…", systemImage: "trash")
                                }
                            }
                        }
                    }

                    Button(action: onCreateFile) {
                        Image(systemName: "plus")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.tint)
                            .frame(width: 36, height: 36)
                            .background {
                                Circle()
                                    .fill(Color.accentColor.opacity(0.14))
                            }
                            .overlay {
                                Circle()
                                    .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.5)
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("New Source File")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
            }
            .onChange(of: activeFilePath) { _, newPath in
                guard let newPath else { return }
                withAnimation(.snappy(duration: 0.25)) {
                    proxy.scrollTo(newPath, anchor: .center)
                }
            }
            .onAppear {
                if let activeFilePath {
                    proxy.scrollTo(activeFilePath, anchor: .center)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct LCStudioFileTabPill: View {
    let filePath: String
    let displayLabel: String
    let isSelected: Bool
    let isDirty: Bool
    let diagnosticSeverity: LCStudioDiagnosticSeverity?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 5) {
                Image(systemName: fileIcon(for: filePath))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(fileTint(for: filePath))
                    .accessibilityHidden(true)

                Text(displayLabel)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .lineLimit(1)

                if isDirty {
                    Circle()
                        .fill(.orange)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("Unsaved changes")
                }

                if let diagnosticSeverity, diagnosticSeverity != .note {
                    Image(systemName: diagnosticSeverity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(diagnosticSeverity == .error ? Color.red : Color.orange)
                        .accessibilityLabel(diagnosticSeverity == .error ? "Has build errors" : "Has build warnings")
                }
            }
            .padding(.horizontal, 11)
            .frame(minHeight: 36)
            .background {
                Capsule()
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08))
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        isSelected ? Color.accentColor.opacity(0.55) : Color.secondary.opacity(0.16),
                        lineWidth: isSelected ? 1 : 0.5
                    )
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func fileIcon(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "h", "m", "mm", "c", "cpp": return "chevron.left.forwardslash.chevron.right"
        case "json", "plist", "xml": return "curlybraces"
        case "md", "txt": return "doc.text"
        default: return "doc"
        }
    }

    private func fileTint(for path: String) -> Color {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return .orange
        case "h", "m", "mm", "c", "cpp": return .blue
        case "json", "plist", "xml": return .purple
        case "md": return .teal
        default: return .secondary
        }
    }
}

// MARK: - Code Editor Meta & Action Header Bar

private struct LCStudioEditorMetaBar: View {
    let filePath: String
    let sdkVersion: String
    let minimumIOSVersion: String
    let isDirty: Bool
    let isAgentRunning: Bool
    let onSave: () -> Void
    let onRevert: () -> Void
    let onTapSDKBadge: () -> Void
    let onAskAgent: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    LCAgentBadgePill(languageDisplayName(for: filePath), tint: languageTint(for: filePath))
                        .fixedSize()

                    Button(action: onTapSDKBadge) {
                        LCAgentBadgePill("SDK \(sdkVersion) · iOS \(minimumIOSVersion)+", tint: .blue)
                            .fixedSize()
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Target SDK \(sdkVersion), minimum iOS \(minimumIOSVersion). Opens Build Settings.")

                    Text(filePath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }

            if isDirty && !isAgentRunning {
                Button("Revert", action: onRevert)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .fixedSize()

                Button("Save", action: onSave)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                    .fixedSize()
            }

            Button(action: onAskAgent) {
                Label("Ask Agent", systemImage: "sparkles")
                    .labelStyle(.iconOnly)
                    .font(.caption.weight(.semibold))
                    .frame(width: 36, height: 36)
                    .background {
                        Circle()
                            .fill(Color.accentColor.opacity(0.14))
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Ask AI Agent about \(LCAgentDisplayHelpers.fileDisplayName(for: filePath))")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 1)
        .background {
            Color(uiColor: .secondarySystemBackground).opacity(0.6)
        }
    }

    private func languageDisplayName(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": return "Swift"
        case "m", "mm": return "Obj-C"
        case "h", "c", "cpp", "hpp": return "C/C++"
        case "json": return "JSON"
        case "plist", "xml", "entitlements": return "XML"
        case "md", "markdown": return "Markdown"
        default: return "Text"
        }
    }

    private func languageTint(for path: String) -> Color {
        switch (path as NSString).pathExtension.lowercased() {
        case "swift": return .orange
        case "m", "mm", "h", "c", "cpp", "hpp": return .blue
        case "json", "plist", "xml", "entitlements": return .purple
        case "md", "markdown": return .teal
        default: return .secondary
        }
    }
}

// MARK: - Collapsible Diagnostics & Build Log Tray

private struct LCStudioDiagnosticsTray: View {
    let projectName: String
    let sdkVersion: String
    let minimumIOSVersion: String
    let targetDisplayName: String
    let isBuilding: Bool
    let buildStatus: String
    let buildResult: LCStudioBuildResult?
    let isInfrastructureReady: Bool
    @Binding var isExpanded: Bool
    @Binding var activeTab: LCStudioTrayTab
    let onTapDiagnostic: (LCStudioDiagnostic) -> Void
    let onAskAgentToFix: () -> Void
    let onOpenBuildSettings: () -> Void
    let onOpenSDKManager: () -> Void
    let onCopyRawLog: (String) -> Void

    private var isBuildCancelled: Bool {
        guard let buildResult, !buildResult.succeeded else { return false }
        return buildResult.errorCount == 0 && buildResult.rawLog == "Build cancelled by user."
    }

    private var hasFailureOrErrors: Bool {
        guard let buildResult, !isBuildCancelled else { return false }
        return !buildResult.succeeded || buildResult.errorCount > 0
    }

    private var isInfrastructureFailure: Bool {
        guard let buildResult, !buildResult.succeeded, !isBuildCancelled else { return false }
        if !isInfrastructureReady {
            return true
        }
        let combined = (buildResult.diagnostics.map(\.message) + [buildResult.rawLog])
            .joined(separator: "\n")
            .lowercased()
        return combined.contains("on-device toolchain not bundled")
            || combined.contains("on-device swift compiler")
            || combined.contains("no ios sdk installed")
            || combined.contains("remote mac xcode builder url is not configured")
    }

    private var conciseFixLabel: String {
        let count = buildResult?.errorCount ?? 0
        return count > 0 ? "Fix (\(count))" : "Fix Build"
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()

            // Status Banner Header
            HStack(spacing: 8) {
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        if isBuilding {
                            ProgressView()
                                .controlSize(.small)
                            Text(buildStatus.isEmpty ? "Building \(projectName)…" : buildStatus)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        } else if let buildResult {
                            if isBuildCancelled {
                                Image(systemName: "slash.circle")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)

                                Text("Build cancelled")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else {
                                Image(systemName: buildResult.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(buildResult.succeeded ? Color.green : Color.red)
                                    .accessibilityHidden(true)

                                Text(buildResult.summaryText)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                            }
                        } else {
                            Image(systemName: "hammer")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text("Ready · \(targetDisplayName) · SDK \(sdkVersion) (iOS \(minimumIOSVersion)+)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }

                        Spacer(minLength: 4)

                        if let buildResult, !isBuilding, !isBuildCancelled {
                            if buildResult.errorCount > 0 {
                                LCAgentBadgePill("\(buildResult.errorCount)", systemImage: "xmark.octagon.fill", tint: .red)
                                    .fixedSize()
                            }
                            if buildResult.warningCount > 0 {
                                LCAgentBadgePill("\(buildResult.warningCount)", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                                    .fixedSize()
                            }
                        }

                        Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isExpanded ? "Collapse Build Diagnostics Tray" : "Expand Build Diagnostics Tray")

                if !isBuilding && hasFailureOrErrors && !isExpanded {
                    if isInfrastructureFailure {
                        Button(action: onOpenBuildSettings) {
                            Label("Build Settings", systemImage: "slider.horizontal.3")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .fixedSize()
                        .accessibilityLabel("Open Build Settings to configure toolchain or Remote Builder")
                    } else {
                        Button(action: onAskAgentToFix) {
                            Label(conciseFixLabel, systemImage: "sparkles")
                                .font(.caption2.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                        .fixedSize()
                        .accessibilityLabel("Ask Agent to Fix Build Errors")
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if isExpanded {
                Divider()

                VStack(spacing: 8) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            trayTabPicker
                                .frame(minWidth: 160, maxWidth: 210)
                            Spacer(minLength: 6)
                            trayHeaderActions
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            trayTabPicker
                            if hasTrayHeaderActions {
                                HStack(spacing: 8) {
                                    Spacer(minLength: 0)
                                    trayHeaderActions
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

                    if !isBuilding && isInfrastructureFailure {
                        HStack(spacing: 8) {
                            Button(action: onOpenBuildSettings) {
                                Label("Build Settings", systemImage: "slider.horizontal.3")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button(action: onOpenSDKManager) {
                                Label("SDK Manager", systemImage: "cpu")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .padding(.horizontal, 12)
                    }

                    Group {
                        if activeTab == .diagnostics {
                            LCStudioDiagnosticsListContent(
                                buildResult: buildResult,
                                onTapDiagnostic: onTapDiagnostic
                            )
                        } else {
                            LCStudioRawLogContent(
                                rawLog: buildResult?.rawLog ?? "",
                                backendUsed: buildResult?.backendUsed
                            )
                        }
                    }
                    .frame(height: 190)
                }
            }
        }
        .background {
            Color(uiColor: .secondarySystemBackground)
        }
    }

    private var trayTabPicker: some View {
        Picker("Build Output", selection: $activeTab) {
            Text("Issues (\(buildResult?.diagnostics.count ?? 0))")
                .tag(LCStudioTrayTab.diagnostics)
            Text("Build Log")
                .tag(LCStudioTrayTab.rawLog)
        }
        .pickerStyle(.segmented)
    }

    private var canShowCopyLog: Bool {
        activeTab == .rawLog && !(buildResult?.rawLog.isEmpty ?? true)
    }

    private var canShowFixWithAgent: Bool {
        !isBuilding && hasFailureOrErrors && !isInfrastructureFailure
    }

    private var hasTrayHeaderActions: Bool {
        canShowCopyLog || canShowFixWithAgent
    }

    @ViewBuilder
    private var trayHeaderActions: some View {
        HStack(spacing: 6) {
            if canShowCopyLog, let log = buildResult?.rawLog {
                Button {
                    onCopyRawLog(log)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            }

            if canShowFixWithAgent {
                Button(action: onAskAgentToFix) {
                    Label(conciseFixLabel, systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("Ask Agent to Fix Build Errors")
            }
        }
    }
}

private struct LCStudioDiagnosticsListContent: View {
    let buildResult: LCStudioBuildResult?
    let onTapDiagnostic: (LCStudioDiagnostic) -> Void

    var body: some View {
        if let buildResult, !buildResult.diagnostics.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(buildResult.diagnostics) { diagnostic in
                        LCStudioDiagnosticRow(
                            diagnostic: diagnostic,
                            onTap: { onTapDiagnostic(diagnostic) }
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        } else {
            VStack(spacing: 6) {
                Spacer()
                Image(systemName: buildResult?.succeeded == true ? "checkmark.seal.fill" : "doc.text.magnifyingglass")
                    .font(.title3)
                    .foregroundStyle(buildResult?.succeeded == true ? Color.green : Color.secondary)
                    .accessibilityHidden(true)
                Text(
                    buildResult == nil
                        ? "Run a build to view compiler diagnostics and jump to lines."
                        : (buildResult?.succeeded == true ? "No compiler errors or warnings." : "No structured diagnostics parsed — open Build Log for raw output.")
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        }
    }
}

private struct LCStudioDiagnosticRow: View {
    let diagnostic: LCStudioDiagnostic
    let onTap: () -> Void

    private var severityTint: Color {
        switch diagnostic.severity {
        case .error: return .red
        case .warning: return .orange
        case .note: return .blue
        }
    }

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: diagnostic.severity.systemImage)
                    .font(.caption)
                    .foregroundStyle(severityTint)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(diagnostic.message)
                        .font(.caption.monospaced())
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)

                    if let location = diagnostic.locationText {
                        Text(location)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }

                Spacer(minLength: 4)

                if diagnostic.filePath != nil {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(severityTint.opacity(0.09))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(diagnostic.severity.displayName): \(diagnostic.message)\(diagnostic.locationText.map { " at \($0)" } ?? "")")
    }
}

private struct LCStudioRawLogContent: View {
    let rawLog: String
    let backendUsed: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if let backendUsed, !backendUsed.isEmpty {
                    LCAgentBadgePill("Backend: \(backendUsed)", tint: .secondary)
                }

                Text(rawLog.isEmpty ? "No build log yet. Tap Build (hammer) to compile this project." : rawLog)
                    .font(.caption2.monospaced())
                    .foregroundStyle(rawLog.isEmpty ? .secondary : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)
        }
    }
}

// MARK: - Empty States

private struct LCStudioIDEEmptyProjectsView: View {
    let onCreateProject: () -> Void
    let onImportZip: () -> Void
    let onImportGitHub: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            ContentUnavailableView {
                Label("No Studio Projects", systemImage: "hammer.fill")
            } description: {
                Text("Create an on-device Swift project, import a ZIP archive, or clone a GitHub repository to code, compile, and run inside LiveContainer.")
            } actions: {
                GlassEffectContainer(spacing: 10) {
                    VStack(spacing: 10) {
                        Button(action: onCreateProject) {
                            Label("Create Studio Project", systemImage: "folder.badge.plus")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.glassProminent)

                        HStack(spacing: 10) {
                            Button(action: onImportZip) {
                                Label("Import ZIP", systemImage: "doc.zipper")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.glass)

                            Button(action: onImportGitHub) {
                                Label("Import GitHub", systemImage: "arrow.down.circle")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.glass)
                        }
                    }
                }
            }
            Spacer()
        }
        .padding()
    }
}

private struct LCStudioIDEEmptyFilesView: View {
    let onCreateFile: () -> Void

    var body: some View {
        VStack {
            Spacer()
            ContentUnavailableView {
                Label("No Source Files", systemImage: "doc.text")
            } description: {
                Text("Create a Swift or Objective-C file, or switch to the AI Agent tab to generate your app.")
            } actions: {
                Button(action: onCreateFile) {
                    Label("New Source File", systemImage: "doc.badge.plus")
                }
                .buttonStyle(.glassProminent)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - New Project, New File & GitHub Import Sheets

private struct LCStudioNewProjectSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onCreate: (String, LCStudioProjectTemplate) -> Void

    @State private var projectName = ""
    @State private var selectedTemplate: LCStudioProjectTemplate = .swiftui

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
                    ForEach(LCStudioProjectTemplate.allCases) { item in
                        Button {
                            selectedTemplate = item
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: item.systemImage)
                                    .font(.title3)
                                    .foregroundStyle(.tint)
                                    .frame(width: 26)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(item.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer(minLength: 6)

                                if selectedTemplate == item {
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
        guard !cleaned.isEmpty else {
            errorMessage = "Enter a valid relative file path."
            return
        }

        let lower = cleaned.lowercased()
        if lower == "project.json"
            || lower == "build-settings.json"
            || lower == ".build"
            || lower.hasPrefix(".build/") {
            errorMessage = "'\(cleaned)' is a protected Studio workspace path and cannot be created or overwritten here."
            return
        }

        do {
            let destination = try LCStudioProjectStore.resolveSafePath(projectId: projectId, relativePath: cleaned)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDir) {
                errorMessage = isDir.boolValue
                    ? "A folder already exists at '\(cleaned)'."
                    : "A file already exists at '\(cleaned)'. Choose another name to avoid overwriting it."
                return
            }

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
            LCStudioProjectStore.touchProjectUpdatedAt(id: projectId)
            onCreated(cleaned)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

private struct LCStudioGitHubImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onImported: (LCStudioProjectInfo) -> Void

    @State private var repoURL = ""
    @State private var branch = ""
    @State private var token = ""
    @State private var isImporting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://github.com/owner/repo", text: $repoURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("GitHub Repository URL")

                    TextField("Branch (optional, default main)", text: $branch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("Git Branch")

                    SecureField("Personal Access Token (optional, for private repos)", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                        .accessibilityLabel("GitHub Personal Access Token")
                } header: {
                    Text("GitHub Repository")
                } footer: {
                    Text("Downloads the repository archive directly into LiveContainer StudioProjects.")
                }

                if isImporting {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Downloading and importing repository…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Import from GitHub")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .disabled(isImporting)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Import") {
                        Task { await runImport() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isImporting || repoURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert("GitHub Import Failed", item: $errorMessage) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
        }
    }

    private func runImport() async {
        let trimmedURL = repoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }

        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)

        isImporting = true
        defer { isImporting = false }

        do {
            let project = try await LCStudioBuildManager.shared.importProjectFromGitHub(
                repoURLString: trimmedURL,
                branch: trimmedBranch.isEmpty ? "main" : trimmedBranch,
                token: trimmedToken.isEmpty ? nil : trimmedToken
            )
            onImported(project)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
