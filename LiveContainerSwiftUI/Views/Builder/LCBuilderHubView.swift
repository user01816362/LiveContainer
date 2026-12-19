//
//  LCBuilderHubView.swift
//  LiveContainerSwiftUI
//
//  Dedicated 5-tab Liquid Glass Builder Hub (`Projects`, `Editor`, `Console`,
//  `SDKs`, `Settings`) with cross-tab routing from diagnostics, deep links,
//  and the Modules tab.
//

import SwiftUI

struct LCBuilderHubView: View {
    @EnvironmentObject private var sharedModel: SharedModel
    private let agentManager = LCAgentSessionManager.shared
    private let buildManager = LCStudioBuildManager.shared
    private let sdkManager = LCSDKManager.shared

    @State private var selectedProjectId: String?
    @State private var editorRequestedFilePath: String?
    @State private var editorRequestedLine: Int?

    private var consoleErrorBadgeCount: Int {
        guard let projectId = selectedProjectId,
              let result = buildManager.lastBuildByProject[projectId],
              !result.succeeded else {
            return 0
        }
        return result.errorCount
    }

    var body: some View {
        TabView(selection: $sharedModel.activeBuilderTab) {
            Tab("Projects", systemImage: "folder", value: LCBuilderTab.projects) {
                LCBuilderProjectsTab(
                    selectedProjectId: $selectedProjectId,
                    onOpenProjectInEditor: { projectId in
                        openProjectInEditor(projectId: projectId)
                    },
                    onDismissBuilder: dismissBuilder
                )
            }

            Tab("Editor", systemImage: "chevron.left.forwardslash.chevron.right", value: LCBuilderTab.editor) {
                LCBuilderEditorTab(
                    selectedProjectId: $selectedProjectId,
                    requestedFilePath: $editorRequestedFilePath,
                    requestedLine: $editorRequestedLine,
                    onOpenConsole: {
                        sharedModel.activeBuilderTab = .console
                    },
                    onOpenSDKs: {
                        sharedModel.activeBuilderTab = .sdks
                    },
                    onDismissBuilder: dismissBuilder
                )
            }

            Tab("Console", systemImage: "terminal", value: LCBuilderTab.console) {
                LCBuilderConsoleTab(
                    selectedProjectId: $selectedProjectId,
                    onJumpToDiagnostic: { filePath, line in
                        jumpToDiagnostic(filePath: filePath, line: line)
                    },
                    onDismissBuilder: dismissBuilder
                )
            }
            .badge(consoleErrorBadgeCount)

            Tab("SDKs", systemImage: "shippingbox", value: LCBuilderTab.sdks) {
                LCBuilderSDKsTab(onDismissBuilder: dismissBuilder)
            }

            Tab("Settings", systemImage: "slider.horizontal.3", value: LCBuilderTab.settings) {
                LCBuilderSettingsTab(
                    selectedProjectId: $selectedProjectId,
                    onDismissBuilder: dismissBuilder
                )
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .fullScreenCover(item: $sharedModel.activeDebugApp) { debugApp in
            LCDebugStudioView(appModel: debugApp)
        }
        .task {
            agentManager.buildBridge = buildManager
            agentManager.ensureLoaded()
            sdkManager.reloadSDKs()
            hydrateInitialSelection()
            consumeRoutingRequestIfNeeded()
        }
        .onAppear {
            agentManager.ensureLoaded()
            hydrateInitialSelection()
            consumeRoutingRequestIfNeeded()
        }
        .onChange(of: selectedProjectId) { _, newProjectId in
            if let newProjectId, agentManager.activeProjectId != newProjectId {
                agentManager.selectProject(id: newProjectId)
            }
        }
        .onChange(of: sharedModel.builderRequestedProjectId) { _, _ in
            consumeRoutingRequestIfNeeded()
        }
        .onChange(of: sharedModel.builderRequestedFilePath) { _, _ in
            consumeRoutingRequestIfNeeded()
        }
        .onChange(of: sharedModel.builderRequestedLine) { _, _ in
            consumeRoutingRequestIfNeeded()
        }
    }

    private func dismissBuilder() {
        sharedModel.isBuilderPresented = false
    }

    private func openProjectInEditor(projectId: String) {
        selectedProjectId = projectId
        agentManager.selectProject(id: projectId)
        sharedModel.activeBuilderTab = .editor
    }

    private func jumpToDiagnostic(filePath: String, line: Int) {
        editorRequestedFilePath = filePath
        editorRequestedLine = line > 0 ? line : 1
        sharedModel.activeBuilderTab = .editor
    }

    private func hydrateInitialSelection() {
        guard selectedProjectId == nil else { return }
        if let requested = sharedModel.builderRequestedProjectId, !requested.isEmpty {
            selectedProjectId = requested
        } else if let active = agentManager.activeProjectId, !active.isEmpty {
            selectedProjectId = active
        } else {
            selectedProjectId = LCStudioProjectStore.listProjects().first?.id
        }
    }

    private func consumeRoutingRequestIfNeeded() {
        var didConsume = false

        if let requestedProjectId = sharedModel.builderRequestedProjectId, !requestedProjectId.isEmpty {
            selectedProjectId = requestedProjectId
            agentManager.selectProject(id: requestedProjectId)
            sharedModel.builderRequestedProjectId = nil
            didConsume = true
        }

        if let requestedFilePath = sharedModel.builderRequestedFilePath, !requestedFilePath.isEmpty {
            editorRequestedFilePath = requestedFilePath
            sharedModel.builderRequestedFilePath = nil
            didConsume = true
        }

        if let requestedLine = sharedModel.builderRequestedLine {
            editorRequestedLine = requestedLine
            sharedModel.builderRequestedLine = nil
            didConsume = true
        }

        if didConsume && (editorRequestedFilePath != nil || editorRequestedLine != nil) {
            sharedModel.activeBuilderTab = .editor
        }
    }
}
