//
//  LCBuilderConsoleTab.swift
//  LiveContainerSwiftUI
//
//  Dedicated Console tab for LiveContainer Builder: context-aware Liquid Glass
//  hero build controls, Appwright telemetry strip, diagnostics with jump-to-line
//  and Agent fix handoff, searchable build log, and build history.
//

import SwiftUI
import UIKit

private enum LCBuilderConsoleSegment: String, CaseIterable, Identifiable {
    case issues, log, history
    var id: String { rawValue }
}

struct LCBuilderConsoleTab: View {
    @EnvironmentObject private var sharedModel: SharedModel
    @Binding var selectedProjectId: String?
    let onJumpToDiagnostic: (String, Int) -> Void
    let onDismissBuilder: () -> Void

    private let buildManager = LCStudioBuildManager.shared

    @State private var segment: LCBuilderConsoleSegment = .issues
    @State private var isExporting = false
    @State private var shareItems: [Any]?
    @State private var showShareSheet = false
    @State private var errorMessage: String?
    @State private var statusToast: String?

    private var activeProject: LCStudioProjectInfo? {
        if let id = selectedProjectId, let project = LCStudioProjectStore.loadProject(id: id) {
            return project
        }
        return LCStudioProjectStore.listProjects().first
    }

    private var activeSettings: LCStudioBuildSettings {
        guard let project = activeProject else { return LCStudioBuildSettings() }
        return buildManager.loadSettings(for: project.id)
    }

    private var activeResult: LCStudioBuildResult? {
        if let id = activeProject?.id {
            return buildManager.lastBuildByProject[id]
                ?? buildManager.buildHistory.first(where: { $0.projectId == id })
        }
        return buildManager.buildHistory.first
    }

    var body: some View {
        NavigationStack {
            Group {
                if let project = activeProject {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            heroBuildCard(project: project, settings: activeSettings)
                            LCBuilderTelemetryStrip(
                                buildResult: activeResult,
                                isBuilding: buildManager.isBuilding,
                                buildStatus: buildManager.buildStatus
                            )
                            Picker("Console View", selection: $segment) {
                                Text("Issues (\(activeResult?.diagnostics.count ?? 0))").tag(LCBuilderConsoleSegment.issues)
                                Text("Build Log").tag(LCBuilderConsoleSegment.log)
                                Text("History").tag(LCBuilderConsoleSegment.history)
                            }
                            .pickerStyle(.segmented)
                            .accessibilityLabel("Console View")

                            segmentBody(project: project)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                    }
                } else {
                    ContentUnavailableView(
                        "No Project Selected",
                        systemImage: "terminal",
                        description: Text("Select or create a project in the Projects tab to build and view logs.")
                    )
                }
            }
            .navigationTitle("Console")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onDismissBuilder) { Image(systemName: "xmark") }
                        .accessibilityLabel("Close Builder")
                }
                if let project = activeProject {
                    ToolbarItem(placement: .topBarTrailing) {
                        Text(project.name).font(.caption.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .sheet(isPresented: $showShareSheet, onDismiss: { shareItems = nil }) {
                if let shareItems {
                    ActivityViewController(activityItems: shareItems).presentationDetents([.medium, .large])
                }
            }
            .alert("Build Console", item: $errorMessage) { _ in Button("OK", role: .cancel) {} } message: { Text($0) }
            .overlay(alignment: .bottom) {
                if let statusToast {
                    Text(statusToast).font(.caption.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .glassEffect(.regular, in: .capsule).padding(.bottom, 12).transition(.opacity)
                }
            }
            .task(id: statusToast) {
                guard statusToast != nil else { return }
                try? await Task.sleep(for: .seconds(2.2)); statusToast = nil
            }
        }
    }

    // MARK: - Context-Aware Hero Bar

    private func heroBuildCard(project: LCStudioProjectInfo, settings: LCStudioBuildSettings) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if buildManager.isBuilding {
                Button(role: .destructive) { buildManager.cancelBuild() } label: {
                    Label("Cancel Build", systemImage: "stop.fill")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .tint(.red)

                ProgressView(value: min(max(buildManager.currentPhaseProgress, 0), 1)).tint(.accentColor)

                HStack {
                    Text(buildManager.buildStatus.isEmpty ? "Building \(project.name)…" : buildManager.buildStatus)
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text("\(Int((min(max(buildManager.currentPhaseProgress, 0), 1) * 100).rounded()))%")
                        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                }
            } else {
                let primary = primaryAction(for: settings.targetType)
                Button { runBuild(project: project, launchMode: primary.mode, clean: false) } label: {
                    Label(primary.title, systemImage: primary.icon)
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .disabled(isExporting)

                secondaryActionsRow(project: project, targetType: settings.targetType)
            }
        }
        .padding(12)
        .glassEffect(.regular, in: .rect(cornerRadius: 18, style: .continuous))
    }

    private func secondaryActionsRow(project: LCStudioProjectInfo, targetType: LCStudioTargetType) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                if targetType == .app || targetType == .moduleDylib {
                    Button { runBuild(project: project, launchMode: .buildOnly, clean: false) } label: {
                        Label("Build Only", systemImage: "hammer").font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass).controlSize(.small)
                }
                if !targetType.isLinuxRuntimeTarget {
                    Button { runBuild(project: project, launchMode: .buildOnly, clean: true) } label: {
                        Label("Clean Build", systemImage: "arrow.triangle.2.circlepath").font(.caption.weight(.semibold))
                    }
                    .buttonStyle(.glass).controlSize(.small)
                }

                if let exportMeta = exportMetadata(for: targetType) {
                    Button { exportArtifact(project: project, artifact: exportMeta.artifact) } label: {
                        if isExporting {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label(exportMeta.title, systemImage: "square.and.arrow.up").font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.glass).controlSize(.small).disabled(isExporting)
                }
            }
        }
    }

    @ViewBuilder
    private func segmentBody(project: LCStudioProjectInfo) -> some View {
        switch segment {
        case .issues:
            LCBuilderDiagnosticsList(
                diagnostics: activeResult?.diagnostics ?? [],
                buildSucceeded: activeResult?.succeeded,
                onJumpToDiagnostic: onJumpToDiagnostic,
                onFixWithAgent: { handoffErrorsToAgent(project: project) }
            )
        case .log:
            LCBuilderLogViewer(
                rawLog: activeResult?.rawLog ?? "",
                onCopy: { UIPasteboard.general.string = activeResult?.rawLog ?? ""; statusToast = "Copied build log" },
                onShare: { log in shareItems = [log]; showShareSheet = true }
            )
        case .history:
            if buildManager.buildHistory.isEmpty {
                ContentUnavailableView("No Build History", systemImage: "clock.arrow.circlepath", description: Text("Completed builds appear here."))
                    .padding(.vertical, 24)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(buildManager.buildHistory) { LCBuilderHistoryRow(result: $0) }
                }
            }
        }
    }

    // MARK: - Actions

    private func runBuild(project: LCStudioProjectInfo, launchMode: LCStudioLaunchMode, clean: Bool) {
        Task {
            let result = await buildManager.performBuild(
                projectId: project.id,
                launchMode: launchMode,
                optimizationOverride: nil,
                clean: clean,
                maxCompileJobsOverride: nil,
                attachDebug: launchMode == .installAndDebugStudio,
                showFloatingOverlay: false
            )
            statusToast = result.summaryText
            if !result.succeeded { segment = result.diagnostics.isEmpty ? .log : .issues }
        }
    }

    private func exportArtifact(project: LCStudioProjectInfo, artifact: LCStudioExportArtifact) {
        isExporting = true
        Task {
            defer { isExporting = false }
            do {
                let url = try await buildManager.exportArtifact(projectId: project.id, artifact: artifact)
                shareItems = [url]
                showShareSheet = true
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func handoffErrorsToAgent(project: LCStudioProjectInfo) {
        let result = activeResult
        let errors = (result?.diagnostics ?? []).filter { $0.severity == .error }
        let selected = errors.isEmpty ? (result?.diagnostics ?? []) : errors
        var lines = ["Fix the build errors in **\(project.name)** (iOS SDK \(result?.sdkVersion ?? activeSettings.sdkVersion), min iOS \(result?.minimumIOSVersion ?? activeSettings.minimumIOSVersion))."]
        for (idx, diag) in selected.prefix(20).enumerated() {
            lines.append("\(idx + 1). [\(diag.severity.displayName.uppercased())] `\(diag.locationText ?? "(project)")` — \(diag.message)")
        }
        if selected.isEmpty, let rawLog = result?.rawLog, !rawLog.isEmpty {
            lines.append("```\n\(LCAgentDisplayHelpers.tailLines(of: rawLog, maxLines: 35))\n```")
        }
        sharedModel.openAgent(prompt: lines.joined(separator: "\n"), floating: true)
    }

    private func primaryAction(for targetType: LCStudioTargetType) -> (title: String, icon: String, mode: LCStudioLaunchMode) {
        switch targetType {
        case .app: return ("Build & Run (Stage)", "play.fill", .installAndStage)
        case .moduleDylib: return ("Build & Install Module", "wrench.and.screwdriver.fill", .installOnly)
        case .framework: return ("Build Framework", "shippingbox.fill", .buildOnly)
        case .swiftTests: return ("Build Swift Tests", "checkmark.diamond.fill", .buildOnly)
        case .python: return ("Run Python in Linux", "play.fill", .runInLinux)
        case .webApp: return ("Run Web App in Linux", "globe", .runInLinux)
        }
    }

    private func exportMetadata(for targetType: LCStudioTargetType) -> (title: String, artifact: LCStudioExportArtifact)? {
        switch targetType {
        case .app: return ("Export .ipa", .ipa)
        case .moduleDylib: return ("Export .dylib", .dylib)
        case .framework: return ("Export .framework", .framework)
        case .swiftTests: return nil
        case .python, .webApp: return ("Export Project (.zip)", .projectZip)
        }
    }
}
