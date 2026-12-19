//
//  LCBuilderEditorTab.swift
//  LiveContainerSwiftUI
//
//  Xcode/Appwright-inspired Code Editor tab for LiveContainer Builder featuring
//  live BuildActivityTitle, File Tree drawer, draggable file tabs, hairline build
//  progress bar, contextual notices, collapsible mini-issues bar, and Ask Agent
//  selection handoff.
//

import SwiftUI

private enum LCBuilderEditorSheet: Identifiable {
    case fileTree(projectId: String, projectName: String), newFile(projectId: String), share(URL)

    var id: String {
        switch self {
        case .fileTree(let id, _): return "tree::\(id)"
        case .newFile(let id): return "newFile::\(id)"
        case .share(let url): return "share::\(url.path)"
        }
    }
}

struct LCBuilderEditorTab: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Binding var selectedProjectId: String?
    @Binding var requestedFilePath: String?
    @Binding var requestedLine: Int?
    let onOpenConsole: () -> Void
    let onOpenSDKs: () -> Void
    let onDismissBuilder: () -> Void

    private let agentManager = LCAgentSessionManager.shared
    private let buildManager = LCStudioBuildManager.shared
    private let sdkManager = LCSDKManager.shared

    @State private var buffer = LCBuilderEditorBufferState()
    @State private var jumpToLine: Int?
    @State private var isIssuesExpanded = false
    @State private var activeSheet: LCBuilderEditorSheet?

    private var activeProject: LCStudioProjectInfo? { selectedProjectId.flatMap { LCStudioProjectStore.loadProject(id: $0) } }
    private var lastBuildResult: LCStudioBuildResult? { selectedProjectId.flatMap { buildManager.lastBuildByProject[$0] } }
    private var projectDiagnostics: [LCStudioDiagnostic] { lastBuildResult?.diagnostics ?? [] }
    private var severityByFile: [String: LCStudioDiagnosticSeverity] { LCBuilderWorkspaceIO.severityByFile(from: projectDiagnostics) }

    private var activeFileDiagnostics: [LCStudioDiagnostic] {
        guard let id = selectedProjectId, let path = buffer.activeFilePath else { return [] }
        return buildManager.diagnostics(for: id, filePath: path)
    }

    private var isMissingSDK: Bool {
        sdkManager.resolveSDK(version: buffer.settings.sdkVersion) == nil
            && buffer.settings.remoteBuilderURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Group {
                if let project = activeProject {
                    workspaceBody(for: project)
                } else {
                    ContentUnavailableView("No Project Selected", systemImage: "chevron.left.forwardslash.chevron.right",
                                           description: Text("Select or create a project in the Projects tab to start editing."))
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { editorToolbar }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .fileTree(let projectId, let projectName):
                    LCBuilderFileTreeDrawer(
                        projectId: projectId, projectName: projectName, activeFilePath: buffer.activeFilePath,
                        dirtyFiles: buffer.dirtyFilePaths, diagnosticSeverityByFile: severityByFile,
                        onSelectFile: { buffer.openFile($0, projectId: selectedProjectId) },
                        onFilesMutated: { buffer.refreshAfterMutation(projectId: selectedProjectId, selecting: $0) }
                    )
                    .presentationDetents([.medium, .large])
                case .newFile(let projectId):
                    LCBuilderNewFileSheet(projectId: projectId) {
                        buffer.refreshAfterMutation(projectId: selectedProjectId, selecting: $0)
                    }
                case .share(let url):
                    ActivityViewController(activityItems: [url]).presentationDetents([.medium, .large])
                }
            }
            .alert("Editor", item: $buffer.errorMessage) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
            .onAppear { buffer.syncProject(to: selectedProjectId, buildManager: buildManager); consumeRequestedLocation() }
            .onDisappear { buffer.flushDirtyBuffers() }
            .onChange(of: selectedProjectId) { _, id in buffer.syncProject(to: id, buildManager: buildManager) }
            .onChange(of: requestedFilePath) { _, _ in consumeRequestedLocation() }
            .onChange(of: requestedLine) { _, _ in consumeRequestedLocation() }
            .onChange(of: agentManager.isRunning) { was, now in
                if was && !now { buffer.reloadActiveFileIfClean(projectId: selectedProjectId) }
            }
            .onChange(of: buffer.editorContent) { _, newValue in buffer.updateBufferForActiveEdit(newValue) }
            .task(id: buffer.statusToast) {
                guard buffer.statusToast != nil else { return }
                try? await Task.sleep(for: .seconds(2.2))
                buffer.statusToast = nil
            }
        }
    }

    @ViewBuilder
    private func workspaceBody(for project: LCStudioProjectInfo) -> some View {
        Group {
            if let activeFilePath = buffer.activeFilePath {
                LCStudioCodeEditorView(
                    text: $buffer.editorContent, filePath: activeFilePath, diagnostics: activeFileDiagnostics,
                    jumpToLine: $jumpToLine, isEditable: !agentManager.isRunning, readOnlyLabel: "Agent Editing — Read Only",
                    onSaveShortcut: { buffer.saveFile(activeFilePath, projectId: selectedProjectId) },
                    onBeginEditing: { if isIssuesExpanded { withAnimation(.snappy(duration: 0.2)) { isIssuesExpanded = false } } },
                    onAskAgentSelection: { code, start, end in
                        buffer.flushDirtyBuffers()
                        sharedModel.openAgent(prompt: LCBuilderWorkspaceIO.selectionPrompt(
                            project: project, filePath: activeFilePath, code: code, startLine: start, endLine: end
                        ), floating: true)
                    }
                )
            } else {
                ContentUnavailableView {
                    Label("No Open Files", systemImage: "doc.text")
                } description: { Text("Open a file from the File Tree or create a new source file.") } actions: {
                    Button { activeSheet = .newFile(projectId: project.id) } label: { Label("New File", systemImage: "doc.badge.plus") }
                        .buttonStyle(.glassProminent)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                if !buffer.openFiles.isEmpty {
                    LCBuilderFileTabStrip(
                        openFiles: buffer.openFiles, activeFilePath: buffer.activeFilePath, dirtyFiles: buffer.dirtyFilePaths,
                        diagnosticSeverityByFile: severityByFile,
                        onSelectFile: { buffer.openFile($0, projectId: selectedProjectId) },
                        onCloseFile: { buffer.closeTab($0, projectId: selectedProjectId) },
                        onReorderTabs: { buffer.openFiles = $0 },
                        onSaveFile: { buffer.saveFile($0, projectId: selectedProjectId) },
                        onRevertFile: { buffer.revertFile($0, projectId: selectedProjectId) },
                        onAskAgent: { path in
                            buffer.flushDirtyBuffers()
                            sharedModel.openAgent(prompt: LCBuilderWorkspaceIO.filePrompt(project: project, filePath: path), floating: true)
                        },
                        onCreateFile: { activeSheet = .newFile(projectId: project.id) }
                    )
                    Divider()
                }
                LCBuilderEditorNoticeStrip(
                    isBuilding: buildManager.isBuilding, progress: buildManager.currentPhaseProgress,
                    isAgentRunning: agentManager.isRunning, isMissingSDK: isMissingSDK,
                    targetType: buffer.settings.targetType, lastBuildResult: lastBuildResult,
                    onOpenSDKs: onOpenSDKs, onOpenConsole: onOpenConsole
                )
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !projectDiagnostics.isEmpty {
                LCBuilderMiniIssuesBar(
                    diagnostics: projectDiagnostics, errorCount: lastBuildResult?.errorCount ?? 0,
                    warningCount: lastBuildResult?.warningCount ?? 0, isExpanded: $isIssuesExpanded,
                    onTapDiagnostic: { diag in
                        if let path = diag.filePath, !path.isEmpty { buffer.openFile(path, projectId: selectedProjectId) }
                        if let line = diag.line, line > 0 { jumpToLine = line }
                    },
                    onFixWithAgent: {
                        buffer.flushDirtyBuffers()
                        sharedModel.openAgent(prompt: LCBuilderWorkspaceIO.diagnosticsPrompt(project: project, diagnostics: projectDiagnostics), floating: true)
                    }
                )
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = buffer.statusToast {
                Text(toast).font(.caption.weight(.semibold)).padding(.horizontal, 14).padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule).padding(.bottom, projectDiagnostics.isEmpty ? 14 : 56).transition(.opacity)
            }
        }
    }

    @ToolbarContentBuilder
    private var editorToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            Button(action: onDismissBuilder) { Image(systemName: "xmark") }.accessibilityLabel("Close Builder")
            Button {
                if let p = activeProject { activeSheet = .fileTree(projectId: p.id, projectName: p.name) }
            } label: { Image(systemName: "sidebar.left") }
            .disabled(activeProject == nil).accessibilityLabel("Open File Tree")
        }

        ToolbarItem(placement: .principal) {
            VStack(spacing: 1) {
                Text(activeProject?.name ?? "Editor").font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(activitySubtitle).font(.caption2).foregroundStyle(activitySubtitleColor).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        }

        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if let project = activeProject {
                    Button { activeSheet = .newFile(projectId: project.id) } label: { Label("New File…", systemImage: "doc.badge.plus") }
                    Button { buffer.flushDirtyBuffers(showToast: true) } label: { Label("Save All", systemImage: "square.and.arrow.down.on.square") }
                        .disabled(buffer.dirtyFilePaths.isEmpty)
                    if let path = buffer.activeFilePath {
                        Button { buffer.revertFile(path, projectId: selectedProjectId) } label: { Label("Revert", systemImage: "arrow.uturn.backward") }
                            .disabled(!buffer.dirtyFilePaths.contains(path))
                    }
                    Divider()
                    Button {
                        buffer.flushDirtyBuffers()
                        sharedModel.openAgent(prompt: LCBuilderWorkspaceIO.filePrompt(project: project, filePath: buffer.activeFilePath), floating: true)
                    } label: { Label("Ask Agent (Float)", systemImage: "sparkles") }
                    Button { exportCurrentArtifact(projectId: project.id) } label: { Label("Export Artifact…", systemImage: "square.and.arrow.up") }
                }
            } label: { Image(systemName: "ellipsis.circle") }
            .disabled(activeProject == nil).accessibilityLabel("More Editor Actions")
        }

        ToolbarItem(placement: .topBarPinnedTrailing) {
            if buildManager.isBuilding {
                Button { buildManager.cancelBuild() } label: { Image(systemName: "stop.fill") }
                    .buttonStyle(.glassProminent).tint(.red).accessibilityLabel("Stop Build")
            } else {
                Button { triggerPrimaryBuild() } label: { Image(systemName: LCBuilderTargetPresentation.buildActionIcon(for: buffer.settings.targetType)) }
                    .buttonStyle(.glassProminent).disabled(activeProject == nil)
                    .accessibilityLabel(LCBuilderTargetPresentation.buildActionTitle(for: buffer.settings.targetType))
            }
        }
    }

    private var activitySubtitle: String {
        if buildManager.isBuilding { return buildManager.buildStatus.isEmpty ? "Building…" : buildManager.buildStatus }
        if let r = lastBuildResult {
            return r.succeeded ? "iOS \(r.sdkVersion) • Built in \(String(format: "%.1fs", max(0, r.durationSeconds)))" : "Failed • \(max(1, r.errorCount)) error(s)"
        }
        return "iOS \(buffer.settings.sdkVersion) • \(buffer.settings.targetType.displayName)"
    }

    private var activitySubtitleColor: Color {
        buildManager.isBuilding ? .accentColor : ((lastBuildResult?.succeeded == false) ? .red : .secondary)
    }

    private func consumeRequestedLocation() {
        guard selectedProjectId != nil else { return }
        buffer.syncProject(to: selectedProjectId, buildManager: buildManager)
        if let path = requestedFilePath, !path.isEmpty { buffer.openFile(path, projectId: selectedProjectId); requestedFilePath = nil }
        if let line = requestedLine { jumpToLine = line; requestedLine = nil }
    }

    private func triggerPrimaryBuild() {
        guard let projectId = selectedProjectId else { return }
        buffer.flushDirtyBuffers()
        buffer.settings = buildManager.loadSettings(for: projectId)
        let mode = LCBuilderTargetPresentation.quickLaunchMode(for: buffer.settings.targetType)
        Task {
            let result = await buildManager.performBuild(
                projectId: projectId, launchMode: mode, optimizationOverride: nil,
                clean: false, maxCompileJobsOverride: nil, attachDebug: false, showFloatingOverlay: true
            )
            buffer.statusToast = result.succeeded ? "Build succeeded" : "Build failed (\(result.errorCount) error(s))"
        }
    }

    private func exportCurrentArtifact(projectId: String) {
        buffer.flushDirtyBuffers()
        let artifact = LCBuilderTargetPresentation.artifactKind(for: buffer.settings.targetType)
        Task {
            do { activeSheet = .share(try await buildManager.exportArtifact(projectId: projectId, artifact: artifact)) }
            catch { buffer.errorMessage = error.localizedDescription }
        }
    }
}
