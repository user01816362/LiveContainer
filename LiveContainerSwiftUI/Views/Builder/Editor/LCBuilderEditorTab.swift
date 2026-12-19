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
    case fileTree(projectId: String, projectName: String)
    case newFile(projectId: String)
    case share(URL)
    case inspectDiagnostics(filePath: String, line: Int, diagnostics: [LCStudioDiagnostic])

    var id: String {
        switch self {
        case .fileTree(let id, _): return "tree::\(id)"
        case .newFile(let id): return "newFile::\(id)"
        case .share(let url): return "share::\(url.path)"
        case .inspectDiagnostics(let path, let line, _): return "inspect::\(path)::\(line)"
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
    private let liveDiagnostics = LCLiveDiagnosticsEngine.shared

    @State private var buffer = LCBuilderEditorBufferState()
    @State private var jumpToLine: Int?
    @State private var isIssuesExpanded = false
    @State private var activeSheet: LCBuilderEditorSheet?

    private var activeProject: LCStudioProjectInfo? { selectedProjectId.flatMap { LCStudioProjectStore.loadProject(id: $0) } }
    private var lastBuildResult: LCStudioBuildResult? { selectedProjectId.flatMap { buildManager.lastBuildByProject[$0] } }
    private var projectDiagnostics: [LCStudioDiagnostic] { lastBuildResult?.diagnostics ?? [] }

    private var activeFileDiagnostics: [LCStudioDiagnostic] {
        guard let id = selectedProjectId, let path = buffer.activeFilePath else { return [] }
        let buildDiags = buildManager.diagnostics(for: id, filePath: path)
        return liveDiagnostics.mergedDiagnostics(for: id, filePath: path, buildDiagnostics: buildDiags)
    }

    private var isActiveFileDiagnosticsStale: Bool {
        guard let path = buffer.activeFilePath else { return false }
        return liveDiagnostics.isStale(filePath: path)
    }

    private var mergedProjectDiagnostics: [LCStudioDiagnostic] {
        guard let activePath = buffer.activeFilePath else { return projectDiagnostics }
        let otherFiles = projectDiagnostics.filter { diag in
            guard let p = diag.filePath, !p.isEmpty else { return true }
            return p != activePath && !p.hasSuffix("/\(activePath)") && !activePath.hasSuffix("/\(p)")
        }
        return activeFileDiagnostics + otherFiles
    }

    private var mergedErrorCount: Int {
        mergedProjectDiagnostics.reduce(into: 0) { if $1.severity == .error { $0 += 1 } }
    }

    private var mergedWarningCount: Int {
        mergedProjectDiagnostics.reduce(into: 0) { if $1.severity == .warning { $0 += 1 } }
    }

    private var severityByFile: [String: LCStudioDiagnosticSeverity] {
        LCBuilderWorkspaceIO.severityByFile(from: mergedProjectDiagnostics)
    }

    private var isMissingSDK: Bool {
        buffer.settings.targetType.requiresIOSSDK
            && sdkManager.resolveSDK(version: buffer.settings.sdkVersion) == nil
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
                case .inspectDiagnostics(let filePath, let line, let lineDiagnostics):
                    LCBuilderLineDiagnosticsSheet(
                        filePath: filePath,
                        line: line,
                        diagnostics: lineDiagnostics,
                        canApplyQuickFix: !agentManager.isRunning,
                        onApplyQuickFix: { diag in
                            applyQuickFix(diag)
                        },
                        onFixWithAgent: { diag in
                            fixDiagnosticWithAgent(diag, filePath: filePath, line: line)
                        }
                    )
                    .presentationDetents([.medium, .large])
                }
            }
            .alert("Editor", item: $buffer.errorMessage) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
            .onAppear {
                buffer.syncProject(to: selectedProjectId, buildManager: buildManager)
                consumeRequestedLocation()
                scheduleLiveDiagnostics(content: buffer.editorContent, markStale: false)
            }
            .onDisappear { buffer.flushDirtyBuffers() }
            .onChange(of: selectedProjectId) { _, id in
                buffer.syncProject(to: id, buildManager: buildManager)
                scheduleLiveDiagnostics(content: buffer.editorContent, markStale: false)
            }
            .onChange(of: requestedFilePath) { _, _ in consumeRequestedLocation() }
            .onChange(of: requestedLine) { _, _ in consumeRequestedLocation() }
            .onChange(of: agentManager.isRunning) { was, now in
                if was && !now {
                    buffer.reloadActiveFileIfClean(projectId: selectedProjectId)
                    scheduleLiveDiagnostics(content: buffer.editorContent, markStale: false)
                }
            }
            .onChange(of: buffer.activeFilePath) { _, _ in
                scheduleLiveDiagnostics(content: buffer.editorContent, markStale: false)
            }
            .onChange(of: buffer.editorContent) { _, newValue in
                buffer.updateBufferForActiveEdit(newValue)
                scheduleLiveDiagnostics(content: newValue, markStale: true)
            }
            .onChange(of: lastBuildResult?.id) { _, _ in
                if let path = buffer.activeFilePath {
                    liveDiagnostics.clearStaleFlag(for: path)
                }
            }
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
                    text: $buffer.editorContent,
                    filePath: activeFilePath,
                    diagnostics: activeFileDiagnostics,
                    jumpToLine: $jumpToLine,
                    isEditable: !agentManager.isRunning,
                    readOnlyLabel: "Agent Editing — Read Only",
                    isDiagnosticsStale: isActiveFileDiagnosticsStale,
                    onSaveShortcut: { buffer.saveFile(activeFilePath, projectId: selectedProjectId) },
                    onBeginEditing: { if isIssuesExpanded { withAnimation(.snappy(duration: 0.2)) { isIssuesExpanded = false } } },
                    onAskAgentSelection: { code, start, end in
                        buffer.flushDirtyBuffers()
                        sharedModel.openAgent(prompt: LCBuilderWorkspaceIO.selectionPrompt(
                            project: project, filePath: activeFilePath, code: code, startLine: start, endLine: end
                        ), floating: true)
                    },
                    onInspectLineDiagnostics: { line, lineDiags in
                        activeSheet = .inspectDiagnostics(filePath: activeFilePath, line: line, diagnostics: lineDiags)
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
            if !mergedProjectDiagnostics.isEmpty {
                LCBuilderMiniIssuesBar(
                    diagnostics: mergedProjectDiagnostics,
                    errorCount: mergedErrorCount,
                    warningCount: mergedWarningCount,
                    isExpanded: $isIssuesExpanded,
                    onTapDiagnostic: { diag in
                        if let path = diag.filePath, !path.isEmpty { buffer.openFile(path, projectId: selectedProjectId) }
                        if let line = diag.line, line > 0 { jumpToLine = line }
                    },
                    onFixWithAgent: {
                        buffer.flushDirtyBuffers()
                        sharedModel.openAgent(prompt: LCBuilderWorkspaceIO.diagnosticsPrompt(project: project, diagnostics: mergedProjectDiagnostics), floating: true)
                    }
                )
            }
        }
        .overlay(alignment: .bottom) {
            if let toast = buffer.statusToast {
                Text(toast).font(.caption.weight(.semibold)).padding(.horizontal, 14).padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule).padding(.bottom, mergedProjectDiagnostics.isEmpty ? 14 : 56).transition(.opacity)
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
        if liveDiagnostics.isChecking, let label = liveDiagnostics.lastCheckLabel {
            return label
        }
        if buffer.settings.targetType.isLinuxRuntimeTarget {
            if let r = lastBuildResult {
                return r.succeeded
                    ? "Linux OS · \(buffer.settings.targetType.displayName) · \(String(format: "%.1fs", max(0, r.durationSeconds)))"
                    : "Linux OS · Failed (\(max(1, r.errorCount)) error(s))"
            }
            return "Linux OS · \(buffer.settings.targetType.displayName)"
        }
        if let r = lastBuildResult {
            return r.succeeded ? "iOS \(r.sdkVersion) • Built in \(String(format: "%.1fs", max(0, r.durationSeconds)))" : "Failed • \(max(1, r.errorCount)) error(s)"
        }
        return "iOS \(buffer.settings.sdkVersion) • \(buffer.settings.targetType.displayName)"
    }

    private var activitySubtitleColor: Color {
        if buildManager.isBuilding || liveDiagnostics.isChecking { return .accentColor }
        return (lastBuildResult?.succeeded == false) ? .red : .secondary
    }

    private func scheduleLiveDiagnostics(content: String, markStale: Bool) {
        guard let projectId = selectedProjectId, let activeFilePath = buffer.activeFilePath else { return }
        liveDiagnostics.scheduleCheck(
            projectId: projectId,
            filePath: activeFilePath,
            content: content,
            settings: buffer.settings,
            markStale: markStale
        )
    }

    private func applyQuickFix(_ diagnostic: LCStudioDiagnostic) {
        guard !agentManager.isRunning else { return }
        guard let updated = LCLiveDiagnosticsEngine.applyQuickFix(diagnostic, to: buffer.editorContent) else {
            buffer.statusToast = "Could not apply quick-fix"
            return
        }
        buffer.editorContent = updated
        activeSheet = nil
        buffer.statusToast = diagnostic.quickFixTitle.map { "Applied: \($0)" } ?? "Applied quick-fix"
    }

    private func fixDiagnosticWithAgent(_ diagnostic: LCStudioDiagnostic, filePath: String, line: Int) {
        guard let project = activeProject else { return }
        buffer.flushDirtyBuffers()
        activeSheet = nil

        let snippet = Self.surroundingCodeSnippet(in: buffer.editorContent, aroundLine: line, radius: 6)
        let sourceLabel = Self.diagnosticSourceLabel(diagnostic.source)
        let rulePart = diagnostic.ruleId.map { " [\($0)]" } ?? ""
        let colPart = diagnostic.column.map { ":\($0)" } ?? ""
        let prompt = """
        Fix this \(diagnostic.severity.displayName.lowercased()) in project "\(project.name)" at `\(filePath):\(line)\(colPart)` (\(sourceLabel)\(rulePart)):
        > \(diagnostic.message)

        Surrounding code in `\(filePath)`:
        ```
        \(snippet)
        ```
        Apply a clean, minimal fix and explain why it occurred.
        """
        sharedModel.openAgent(prompt: prompt, floating: true)
    }

    private static func surroundingCodeSnippet(in content: String, aroundLine line: Int, radius: Int) -> String {
        let lines = content.components(separatedBy: "\n")
        guard !lines.isEmpty else { return "" }
        let start = max(1, line - radius)
        let end = min(lines.count, line + radius)
        return (start...end).map { num in
            let marker = num == line ? ">" : " "
            return "\(marker) \(num) | \(lines[num - 1])"
        }.joined(separator: "\n")
    }

    private static func diagnosticSourceLabel(_ source: LCStudioDiagnosticSource?) -> String {
        switch source {
        case .build, .none: return "Compiler"
        case .liveTypecheck: return "Live Check"
        case .staticLint: return "Lint"
        case .linuxLinter: return "Linux CLI"
        }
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

// MARK: - Liquid Glass Line Diagnostics Inspector Sheet

private struct LCBuilderLineDiagnosticsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let filePath: String
    let line: Int
    let diagnostics: [LCStudioDiagnostic]
    let canApplyQuickFix: Bool
    let onApplyQuickFix: (LCStudioDiagnostic) -> Void
    let onFixWithAgent: (LCStudioDiagnostic) -> Void

    private var fileName: String {
        (filePath as NSString).lastPathComponent
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(diagnostics) { diag in
                        diagnosticCard(diag)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle("\(fileName) · Line \(line)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func diagnosticCard(_ diag: LCStudioDiagnostic) -> some View {
        let tint = severityColor(diag.severity)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: diag.severity.systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(tint)

                Text(sourceLabel(diag.source))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(sourceTint(diag.source))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(sourceTint(diag.source).opacity(0.14), in: Capsule())

                if let ruleId = diag.ruleId, !ruleId.isEmpty {
                    Text(ruleId)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color(.tertiarySystemFill), in: Capsule())
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let col = diag.column, col > 0 {
                    Text("Col \(col)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Text(diag.message)
                .font(.callout.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 10) {
                if diag.quickFixReplacement != nil {
                    Button {
                        onApplyQuickFix(diag)
                    } label: {
                        Label(diag.quickFixTitle ?? "Apply Quick-Fix", systemImage: "wand.and.stars")
                            .font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
                    .disabled(!canApplyQuickFix)
                }

                Button {
                    onFixWithAgent(diag)
                } label: {
                    Label("Fix with Agent", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.glass)
                .controlSize(.small)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 16, style: .continuous))
    }

    private func severityColor(_ severity: LCStudioDiagnosticSeverity) -> Color {
        switch severity {
        case .error: return .red
        case .warning: return .orange
        case .note: return .blue
        }
    }

    private func sourceLabel(_ source: LCStudioDiagnosticSource?) -> String {
        switch source {
        case .build, .none: return "Compiler"
        case .liveTypecheck: return "Live Check"
        case .staticLint: return "Lint"
        case .linuxLinter: return "Linux CLI"
        }
    }

    private func sourceTint(_ source: LCStudioDiagnosticSource?) -> Color {
        switch source {
        case .build, .none: return .red
        case .liveTypecheck: return .purple
        case .staticLint: return .orange
        case .linuxLinter: return .teal
        }
    }
}
